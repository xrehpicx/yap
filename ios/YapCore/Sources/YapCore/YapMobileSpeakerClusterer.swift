import Foundation

// Who is speaking, in a meeting recorded on this iPhone.
//
// The microphone hands over one utterance at a time. Each is turned into a voiceprint: a
// short list of numbers that says what the voice sounded like, never what it said.
//
//   neural     256 numbers from the speaker model of the Speaker Separation pack, when
//              that pack is on this iPhone.
//   acoustic   pitch and the shape of the spectrum, worked out here with no model at
//              all (`YapVoiceFingerprint`). Good enough to tell clearly different voices
//              apart, and there from the first meeting.
//
// `YapMobileSpeakerClusterer` groups the voiceprints as they arrive, so a turn has its
// "Speaker 2" the moment it is written down, and goes over all of them once more when the
// meeting stops (`refined()`): fragments of one voice are joined, a one-word stray is
// given to whoever it sounds like, and the speakers are numbered in the order they first
// spoke. Only the voiceprints are kept, and only while the meeting is being recorded, unless
// the user turned on People & Voices: `YapPeopleStore`.

// MARK: - Voiceprints

/// How the speakers of a meeting were told apart.
public enum YapSpeakerEngine: String, Codable, Sendable, CaseIterable {
    /// The speaker model of the Speaker Separation pack.
    case neural
    /// Pitch and timbre, with no model.
    case acoustic
}

/// What one utterance sounded like. Nothing of what was said can be read back from it.
public struct YapVoiceprint: Equatable, Sendable {
    public var engine: YapSpeakerEngine
    public var vector: [Float]
    /// How much speech it was made from.
    public var speechSeconds: Double

    public init(engine: YapSpeakerEngine, vector: [Float], speechSeconds: Double) {
        self.engine = engine
        self.vector = vector
        self.speechSeconds = speechSeconds
    }
}

// MARK: - Names

public enum YapSpeakerLabel {
    /// What a turn is called before anybody is told apart.
    public static let unknown = "Speaker"
    public static let nameLimit = 40

    /// "Speaker 1" for the first voice heard.
    public static func generated(_ index: Int) -> String {
        "Speaker \(index + 1)"
    }

    /// "Speaker", "Speaker 3": a name Yap gave, which the user may want to replace.
    public static func isGenerated(_ name: String) -> Bool {
        let text = YapSpeakerPalette.normalized(name)
        if text == "speaker" { return true }
        guard text.hasPrefix("speaker ") else { return false }
        let number = text.dropFirst("speaker ".count)
        return !number.isEmpty && number.allSatisfy(\.isNumber)
    }

    /// A name as it is stored: trimmed, on one line, no longer than `nameLimit`. `nil`
    /// when nothing is left of it.
    public static func cleaned(_ name: String) -> String? {
        let line = name
            .components(separatedBy: .newlines)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }
        return String(line.prefix(nameLimit)).trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - Clustering

/// Groups the voiceprints of one meeting by who they sound like.
public struct YapMobileSpeakerClusterer: Sendable {
    public struct Config: Equatable, Sendable {
        /// An utterance at least this like a speaker is that speaker.
        public var joinSimilarity: Float
        /// When the meeting stops, two speakers whose averages are at least this alike
        /// are one.
        public var mergeSimilarity: Float
        /// A stray this like a speaker is given to them when the meeting stops.
        public var absorbSimilarity: Float
        /// Less speech than this never starts a new speaker: a short "yeah" does not
        /// say enough about a voice.
        public var minSeedSeconds: Double
        public var maxSpeakers: Int
        /// The oldest voiceprints go when there are more than this.
        public var maxObservations: Int

        public init(
            joinSimilarity: Float,
            mergeSimilarity: Float,
            absorbSimilarity: Float,
            minSeedSeconds: Double = 1.2,
            maxSpeakers: Int = 8,
            maxObservations: Int = 600
        ) {
            self.joinSimilarity = joinSimilarity
            self.mergeSimilarity = mergeSimilarity
            self.absorbSimilarity = absorbSimilarity
            self.minSeedSeconds = minSeedSeconds
            self.maxSpeakers = max(1, maxSpeakers)
            self.maxObservations = max(8, maxObservations)
        }

        /// The speaker model's embeddings, compared by the angle between them. Measured
        /// with the model itself over nine of macOS's built-in voices reading the same
        /// sentences: a full sentence was 0.70 to 0.92 like the rest of its own voice,
        /// and 0.60 at most (0.16 in the middle) like another's. A fragment of a voice
        /// that ends up apart is joined again when the meeting stops, so the line for
        /// joining is drawn where two different voices are rarely on the same side of it.
        public static let neural = Config(joinSimilarity: 0.52, mergeSimilarity: 0.62, absorbSimilarity: 0.40)
        /// The fingerprint is coarser, and its numbers are of another kind: 1 is the same
        /// voice, and two different voices are usually under 0.1. Measured over eight of
        /// macOS's built-in voices reading the same sentences, a full sentence was
        /// usually above 0.6 like the rest of its own voice (0.44 at worst), and 99 pairs
        /// in 100 of different voices were under 0.3. A person in a room varies more than
        /// a synthesized voice, so the line is drawn low: two people who sound alike are
        /// better as one than one person as two.
        public static let acoustic = Config(
            joinSimilarity: 0.34, mergeSimilarity: 0.44, absorbSimilarity: 0.26, minSeedSeconds: 1.5, maxSpeakers: 6
        )

        public static func standard(for engine: YapSpeakerEngine) -> Config {
            engine == .neural ? .neural : .acoustic
        }
    }

    /// Which turn sounded like which speaker.
    public struct Assignment: Equatable, Sendable {
        public var turnID: UUID
        /// 0 for the first speaker heard.
        public var speaker: Int
    }

    struct Observation: Sendable {
        var turnID: UUID
        var vector: [Float]
        var seconds: Double
        var cluster: Int
        /// It is part of what its speaker sounds like, and not only counted with them.
        var isAveraged: Bool
    }

    struct Cluster: Sendable {
        /// The members' vectors, each weighted by how much speech it was made from.
        var sum: [Float]
        var weight: Double
        var count: Int

        var centroid: [Float] {
            guard weight > 0 else { return sum }
            let scale = Float(1 / weight)
            return sum.map { $0 * scale }
        }

        mutating func add(_ vector: [Float], weight added: Double) {
            if sum.count != vector.count { sum = [Float](repeating: 0, count: vector.count) }
            let scale = Float(added)
            for index in vector.indices { sum[index] += vector[index] * scale }
            weight += added
            count += 1
        }
    }

    public let engine: YapSpeakerEngine
    public let config: Config
    private(set) var observations: [Observation] = []
    private(set) var clusters: [Cluster] = []
    private var lastCluster: Int?

    public init(engine: YapSpeakerEngine, config: Config? = nil) {
        self.engine = engine
        self.config = config ?? .standard(for: engine)
    }

    public var speakerCount: Int { clusters.count }
    public var observationCount: Int { observations.count }
    public var isEmpty: Bool { observations.isEmpty }

    /// How alike two voiceprints are: 1 is the same, 0 and below is nothing alike.
    ///
    /// The speaker model's embeddings are compared by the cosine of the angle between
    /// them. The fingerprint's numbers are already in units of how far one voice moves
    /// from one sentence to the next, so there it is how far apart they are.
    public static func similarity(_ a: [Float], _ b: [Float], engine: YapSpeakerEngine) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        switch engine {
        case .neural:
            return cosine(a, b)
        case .acoustic:
            var squared: Float = 0
            for index in a.indices {
                let difference = a[index] - b[index]
                squared += difference * difference
            }
            return exp(-squared / (2 * Float(a.count)))
        }
    }

    public static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0
        var first: Float = 0
        var second: Float = 0
        for index in a.indices {
            dot += a[index] * b[index]
            first += a[index] * a[index]
            second += b[index] * b[index]
        }
        let scale = (first * second).squareRoot()
        return scale > 0 ? dot / scale : 0
    }

    /// The vector as it is kept: an embedding is brought to unit length, so a loud
    /// utterance does not count for more than a quiet one.
    private func prepared(_ vector: [Float]) -> [Float]? {
        guard !vector.isEmpty, vector.allSatisfy(\.isFinite) else { return nil }
        guard engine == .neural else { return vector }
        let length = vector.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
        guard length > 0 else { return nil }
        return vector.map { $0 / length }
    }

    private func similarity(_ vector: [Float], toCluster index: Int) -> Float {
        Self.similarity(vector, clusters[index].centroid, engine: engine)
    }

    /// How much an utterance counts for in its speaker's average: by its length, up to
    /// ten seconds.
    private static func weight(_ seconds: Double) -> Double {
        min(10, max(0.25, seconds))
    }

    /// Takes one utterance in and says which speaker it sounds like: 0 for the first
    /// voice heard, 1 for the second. `nil` for a voiceprint that cannot be used (another
    /// engine's, or empty), which belongs to nobody.
    @discardableResult
    public mutating func assign(_ voiceprint: YapVoiceprint, turnID: UUID) -> Int? {
        guard voiceprint.engine == engine, let vector = prepared(voiceprint.vector) else { return nil }
        if let first = observations.first, first.vector.count != vector.count { return nil }
        let seconds = max(0, voiceprint.speechSeconds)
        let canSeed = seconds >= config.minSeedSeconds

        var best: (index: Int, similarity: Float)?
        // A speaker with a count of 0 was forgotten, and their place is free.
        for index in clusters.indices where clusters[index].count > 0 {
            let value = similarity(vector, toCluster: index)
            if best == nil || value > best!.similarity { best = (index, value) }
        }

        let chosen: Int
        var isAveraged = true
        if let best, best.similarity >= config.joinSimilarity {
            chosen = best.index
            clusters[chosen].add(vector, weight: Self.weight(seconds))
        } else if best == nil || (canSeed && clusters.count(where: { $0.count > 0 }) < config.maxSpeakers) {
            // The first voice, or one that sounds like nobody so far.
            if let free = clusters.firstIndex(where: { $0.count == 0 }) {
                chosen = free
            } else {
                clusters.append(Cluster(sum: [], weight: 0, count: 0))
                chosen = clusters.count - 1
            }
            clusters[chosen].add(vector, weight: Self.weight(seconds))
        } else if let best {
            // Too short to say, or the room is full: whoever it is most like. Between
            // two that are about as likely, whoever was just speaking. It is counted
            // with them, and left out of what they sound like.
            if let last = lastCluster, last != best.index,
               similarity(vector, toCluster: last) >= best.similarity - 0.06 {
                chosen = last
            } else {
                chosen = best.index
            }
            clusters[chosen].count += 1
            isAveraged = false
        } else {
            return nil
        }

        observations.append(Observation(turnID: turnID, vector: vector, seconds: seconds, cluster: chosen, isAveraged: isAveraged))
        if observations.count > config.maxObservations {
            observations.removeFirst(observations.count - config.maxObservations)
        }
        lastCluster = chosen
        return chosen
    }

    /// Forgets one turn: it was deleted.
    public mutating func remove(turnID: UUID) {
        observations.removeAll { $0.turnID == turnID }
    }

    /// Forgets one turn and takes its voice out of what its speaker sounds like, worked out again
    /// from the utterances that are left. Returns the speaker when none is: nothing is known of them
    /// any more, and the next new voice gets their number.
    mutating func forget(turnID: UUID) -> Int? {
        guard let index = observations.first(where: { $0.turnID == turnID })?.cluster else { return nil }
        remove(turnID: turnID)
        var left = Cluster(sum: [], weight: 0, count: 0)
        for observation in observations where observation.cluster == index && observation.isAveraged {
            left.add(observation.vector, weight: Self.weight(observation.seconds))
        }
        guard left.count > 0 else {
            // What was only counted with them has nobody to belong to.
            observations.removeAll { $0.cluster == index }
            clusters[index] = left
            if lastCluster == index { lastCluster = nil }
            return index
        }
        left.count += observations.count(where: { $0.cluster == index && !$0.isAveraged })
        clusters[index] = left
        return nil
    }

    /// Everything heard, gone over once more: speakers that turned out to be one voice
    /// are joined, every utterance is given to whoever it sounds most like now that all
    /// of them are known, a stray that is close to somebody is theirs, and the speakers
    /// are numbered in the order they first spoke.
    public func refined() -> [Assignment] {
        guard !observations.isEmpty else { return [] }
        var labels = observations.map(\.cluster)

        /// Averages over the utterances long enough to say something about a voice; a
        /// speaker who only ever said short things is averaged over those.
        func centroids(_ labels: [Int]) -> [Int: Cluster] {
            var long: [Int: Cluster] = [:]
            var all: [Int: Cluster] = [:]
            for (index, observation) in observations.enumerated() {
                let weight = Self.weight(observation.seconds)
                all[labels[index], default: Cluster(sum: [], weight: 0, count: 0)].add(observation.vector, weight: weight)
                if observation.seconds >= config.minSeedSeconds {
                    long[labels[index], default: Cluster(sum: [], weight: 0, count: 0)].add(observation.vector, weight: weight)
                }
            }
            return all.reduce(into: [:]) { result, pair in result[pair.key] = long[pair.key] ?? pair.value }
        }

        func merge(_ from: Int, into: Int) {
            for index in labels.indices where labels[index] == from { labels[index] = into }
        }

        /// The two most alike, when they are at least `threshold` alike.
        func closestPair(_ groups: [Int: Cluster], threshold: Float, where allowed: (Cluster, Cluster) -> Bool) -> (Int, Int)? {
            let keys = groups.keys.sorted()
            var best: (pair: (Int, Int), similarity: Float)?
            for (offset, first) in keys.enumerated() {
                for second in keys[(offset + 1)...] {
                    guard let a = groups[first], let b = groups[second], allowed(a, b) else { continue }
                    let value = Self.similarity(a.centroid, b.centroid, engine: engine)
                    if value >= threshold, best == nil || value > best!.similarity {
                        best = ((first, second), value)
                    }
                }
            }
            return best?.pair
        }

        // 1. Speakers whose averages are alike are one voice heard twice.
        while let (first, second) = closestPair(centroids(labels), threshold: config.mergeSimilarity, where: { _, _ in true }) {
            merge(second, into: first)
        }

        // 2. Every utterance to whoever it is most like, a few times over.
        for _ in 0..<4 {
            let groups = centroids(labels)
            guard groups.count > 1 else { break }
            var moved = false
            for (index, observation) in observations.enumerated() {
                var best = labels[index]
                var bestValue = groups[best].map { Self.similarity(observation.vector, $0.centroid, engine: engine) } ?? -1
                for (key, group) in groups where key != labels[index] {
                    let value = Self.similarity(observation.vector, group.centroid, engine: engine)
                    // It moves only for somebody it is clearly more like.
                    if value > bestValue + 0.03 {
                        best = key
                        bestValue = value
                    }
                }
                if best != labels[index] {
                    labels[index] = best
                    moved = true
                }
            }
            if !moved { break }
        }

        // 3. A stray: next to nothing said, and close to somebody who said a lot.
        let total = observations.reduce(0.0) { $0 + $1.seconds }
        let strayLimit = max(3.0, total * 0.04)
        func isStray(_ cluster: Cluster) -> Bool {
            cluster.count <= 2 && cluster.weight < strayLimit
        }
        while let (first, second) = closestPair(
            centroids(labels), threshold: config.absorbSimilarity, where: { isStray($0) != isStray($1) }
        ) {
            let groups = centroids(labels)
            if let a = groups[first], isStray(a) {
                merge(first, into: second)
            } else {
                merge(second, into: first)
            }
        }

        // 4. Numbered in the order they first spoke.
        var order: [Int: Int] = [:]
        return observations.enumerated().map { index, observation in
            let label = labels[index]
            if order[label] == nil { order[label] = order.count }
            return Assignment(turnID: observation.turnID, speaker: order[label] ?? 0)
        }
    }
}

// MARK: - One Meeting's Speakers

/// The speakers of the meeting being recorded: which turn was whose, and what the user
/// has called them so far. Lives for as long as the recording does, and is thrown away
/// with every voiceprint in it once the meeting is saved. What a speaker sounded like is
/// kept after that only for somebody who asked Yap to remember people (`YapPeopleStore`).
public struct YapMeetingSpeakerSession: Sendable {
    public let meetingID: UUID
    public private(set) var clusterer: YapMobileSpeakerClusterer?
    /// A name the user gave to a speaker while the meeting was still going on.
    private var names: [Int: String] = [:]
    private var lastLabel: String?

    public init(meetingID: UUID) {
        self.meetingID = meetingID
    }

    /// `nil` until the first voiceprint has come in.
    public var engine: YapSpeakerEngine? { clusterer?.engine }
    public var speakerCount: Int { clusterer?.speakerCount ?? 0 }
    public var hasVoiceprints: Bool { !(clusterer?.isEmpty ?? true) }
    /// The turns whose voice is counted.
    var measuredTurns: Set<UUID> { Set(clusterer?.observations.map(\.turnID) ?? []) }

    private func label(_ speaker: Int) -> String {
        names[speaker] ?? YapSpeakerLabel.generated(speaker)
    }

    /// Who said the turn that is about to be written down. Without a voiceprint (the
    /// utterance was too short to make one) it is whoever spoke last.
    public mutating func speaker(for voiceprint: YapVoiceprint?, turnID: UUID) -> String {
        if let voiceprint {
            if clusterer == nil {
                clusterer = YapMobileSpeakerClusterer(engine: voiceprint.engine)
            }
            if let speaker = clusterer?.assign(voiceprint, turnID: turnID) {
                let name = label(speaker)
                lastLabel = name
                return name
            }
        }
        return lastLabel ?? YapSpeakerLabel.generated(0)
    }

    /// The user named a speaker while the meeting is still being recorded: what they
    /// say from here on is under that name too.
    public mutating func rename(from old: String, to new: String) {
        guard let name = YapSpeakerLabel.cleaned(new) else { return }
        let key = YapSpeakerPalette.normalized(old)
        for speaker in 0..<speakerCount where YapSpeakerPalette.normalized(label(speaker)) == key {
            names[speaker] = name
        }
        if let last = lastLabel, YapSpeakerPalette.normalized(last) == key { lastLabel = name }
    }

    public mutating func remove(turnID: UUID) {
        clusterer?.remove(turnID: turnID)
    }

    /// The slow half of going over a meeting when it stops: which turn sounded like
    /// which voice, now that all of them are known. Nothing in it is a name, so nothing
    /// the user does while it is being worked out can make it out of date.
    public func refinedAssignments() -> [YapMobileSpeakerClusterer.Assignment] {
        clusterer?.refined() ?? []
    }

    /// What each speaker sounded like, and which turns were theirs: what is kept of a meeting's
    /// voices when the user has asked Yap to remember people. From the utterances long enough
    /// to say something about a voice.
    public func heardVoices(_ assignments: [YapMobileSpeakerClusterer.Assignment], heardAt: Date) -> [YapHeardVoice] {
        guard let clusterer else { return [] }
        let speakers = Dictionary(assignments.map { ($0.turnID, $0.speaker) }, uniquingKeysWith: { a, _ in a })
        var sums: [Int: (cluster: YapMobileSpeakerClusterer.Cluster, turns: [UUID], seconds: Double)] = [:]
        for observation in clusterer.observations {
            guard let speaker = speakers[observation.turnID] else { continue }
            var sum = sums[speaker] ?? (.init(sum: [], weight: 0, count: 0), [], 0)
            sum.turns.append(observation.turnID)
            sum.seconds += observation.seconds
            if observation.seconds >= clusterer.config.minSeedSeconds {
                sum.cluster.add(observation.vector, weight: observation.seconds)
            }
            sums[speaker] = sum
        }
        return sums.sorted { $0.key < $1.key }.compactMap { _, sum in
            guard sum.cluster.count > 0 else { return nil }
            return YapHeardVoice(
                conversationID: meetingID, turnIDs: sum.turns, engine: clusterer.engine, vector: sum.cluster.centroid,
                speechSeconds: sum.seconds, heardAt: heardAt
            )
        }
    }

    /// `refinedAssignments`, off the main thread, for the turns that are still there afterwards.
    ///
    /// The session is a value, and a turn can be taken out of it (`remove`) while this is away: it
    /// is asked for again after every wait, and `nil` ends it.
    ///
    /// - Parameter current: the session as it is now.
    @MainActor
    public static func settledAssignments(
        of current: @MainActor () async -> YapMeetingSpeakerSession?
    ) async -> [YapMobileSpeakerClusterer.Assignment]? {
        await settled(current) { $0.refinedAssignments() }
    }

    /// `heardVoices` in the same way: no voice is worked out with a turn that has been taken out.
    @MainActor
    public static func settledVoices(
        _ assignments: [YapMobileSpeakerClusterer.Assignment], heardAt: Date,
        of current: @MainActor () async -> YapMeetingSpeakerSession?
    ) async -> [YapHeardVoice]? {
        await settled(current) { $0.heardVoices(assignments, heardAt: heardAt) }
    }

    @MainActor
    private static func settled<Result: Sendable>(
        _ current: @MainActor () async -> YapMeetingSpeakerSession?,
        _ work: @escaping @Sendable (YapMeetingSpeakerSession) -> Result
    ) async -> Result? {
        guard var session = await current() else { return nil }
        while true {
            let asked = session
            let result = await Task.detached(priority: .userInitiated) { work(asked) }.value
            guard let now = await current() else { return nil }
            if now.measuredTurns == asked.measuredTurns { return result }
            session = now
        }
    }

    /// The names the turns should have now that the meeting is over, by turn. Only the
    /// turns whose name changes are returned.
    ///
    /// `current` is read at one moment and the result written at another only if nothing
    /// can rename a speaker in between. Where something can (the app, where this takes a
    /// while off the main thread), `refinedAssignments()` is what is carried across, and
    /// the names are read when they are written: `YapSharedStore.settleSpeakers`.
    ///
    /// - Parameter current: what each turn is called now, which is where a name the
    ///   user gave is read from: a speaker most of whose words are under "Raj" stays Raj.
    public func refinedLabels(current: [UUID: String]) -> [UUID: String] {
        Self.labels(for: refinedAssignments(), current: current)
    }

    /// The quick half: what each turn should be called, given which voice it was and
    /// what the turns are called now. Only the turns whose name changes are returned,
    /// and never one that `current` does not have.
    public static func labels(
        for assignments: [YapMobileSpeakerClusterer.Assignment], current: [UUID: String]
    ) -> [UUID: String] {
        guard !assignments.isEmpty else { return [:] }
        let count = (assignments.map(\.speaker).max() ?? 0) + 1

        // The names the user gave, and how many turns of each speaker carry them.
        var support: [Int: [String: Int]] = [:]
        var named: [Int: Int] = [:]
        for assignment in assignments {
            guard let name = current[assignment.turnID] else { continue }
            named[assignment.speaker, default: 0] += 1
            guard !YapSpeakerLabel.isGenerated(name) else { continue }
            support[assignment.speaker, default: [:]][name, default: 0] += 1
        }
        var given: [Int: String] = [:]
        var taken = Set<String>()
        let claims = support
            .flatMap { speaker, names in names.map { (speaker: speaker, name: $0.key, turns: $0.value) } }
            .sorted { $0.turns != $1.turns ? $0.turns > $1.turns : ($0.speaker, $0.name) < ($1.speaker, $1.name) }
        for claim in claims where given[claim.speaker] == nil {
            let key = YapSpeakerPalette.normalized(claim.name)
            if taken.contains(key) {
                // A name somebody has already. Two voices under one name is what the user
                // asked for when most of this one's turns carry it too: they gave both
                // the name, to make them one person. One turn of it among many is a turn
                // that was heard as the wrong voice, and does not bring the name along.
                guard claim.turns * 2 > (named[claim.speaker] ?? 0) else { continue }
            }
            taken.insert(key)
            given[claim.speaker] = claim.name
        }

        // Everybody else is numbered in the order they first spoke.
        var labels: [Int: String] = [:]
        var next = 0
        for speaker in 0..<count {
            if let name = given[speaker] {
                labels[speaker] = name
            } else {
                labels[speaker] = YapSpeakerLabel.generated(next)
                next += 1
            }
        }

        var changed: [UUID: String] = [:]
        for assignment in assignments {
            guard let label = labels[assignment.speaker], current[assignment.turnID] != label,
                  current[assignment.turnID] != nil else { continue }
            changed[assignment.turnID] = label
        }
        return changed
    }
}

// MARK: - Talk Share

/// How much of a meeting one speaker said.
public struct YapSpeakerTalkShare: Equatable, Identifiable, Sendable {
    public var speaker: String
    public var words: Int
    public var turns: Int
    /// 0 to 1, of everything that was said.
    public var fraction: Double

    public var id: String { YapSpeakerPalette.normalized(speaker) }

    /// "54%".
    public var percentLabel: String {
        let percent = Int((fraction * 100).rounded())
        // Somebody who spoke is never shown as having said nothing.
        return "\(fraction > 0 ? max(1, percent) : 0)%"
    }
}

public enum YapMeetingSpeakers {
    /// Each speaker's share of the words, in the order they first spoke. A turn with no
    /// words in it (a sound) still counts as one.
    public static func shares(turns: [YapTranscriptTurn]) -> [YapSpeakerTalkShare] {
        var order: [String] = []
        var tallies: [String: YapSpeakerTalkShare] = [:]
        for turn in turns {
            let key = YapSpeakerPalette.normalized(turn.speaker)
            if tallies[key] == nil {
                order.append(key)
                tallies[key] = YapSpeakerTalkShare(speaker: turn.speaker, words: 0, turns: 0, fraction: 0)
            }
            tallies[key]?.words += max(1, YapLocalVibesBuilder.wordCount(turn.text))
            tallies[key]?.turns += 1
        }
        let total = tallies.values.reduce(0) { $0 + $1.words }
        guard total > 0 else { return [] }
        return order.compactMap { key in
            guard var share = tallies[key] else { return nil }
            share.fraction = Double(share.words) / Double(total)
            return share
        }
    }

    /// The turns with one speaker called something else. Renaming to a name somebody in
    /// the meeting already has makes them one person.
    ///
    /// - Returns: the turns, and how many were changed.
    public static func renaming(
        _ turns: [YapTranscriptTurn], inSession session: UUID, from old: String, to new: String
    ) -> (turns: [YapTranscriptTurn], changed: Int) {
        guard let name = YapSpeakerLabel.cleaned(new) else { return (turns, 0) }
        let key = YapSpeakerPalette.normalized(old)
        guard !key.isEmpty else { return (turns, 0) }
        var changed = 0
        let renamed = turns.map { turn -> YapTranscriptTurn in
            guard turn.sessionId == session, turn.origin != .mac,
                  YapSpeakerPalette.normalized(turn.speaker) == key, turn.speaker != name else { return turn }
            var next = turn
            next.speaker = name
            changed += 1
            return next
        }
        return (renamed, changed)
    }

    /// The turns of one meeting with the speakers worked out when it stopped. What the
    /// speakers are called is read from `turns` as they are handed in, so a name given
    /// since the working out began is the name that is kept. A meeting with no turns
    /// here (it was deleted meanwhile) comes back untouched, as does every other
    /// meeting's turn.
    ///
    /// - Returns: the turns, and how many were changed.
    public static func settling(
        _ turns: [YapTranscriptTurn],
        _ assignments: [YapMobileSpeakerClusterer.Assignment],
        inSession session: UUID
    ) -> (turns: [YapTranscriptTurn], changed: Int) {
        let current = Dictionary(
            turns.filter { $0.sessionId == session }.map { ($0.id, $0.speaker) },
            uniquingKeysWith: { first, _ in first }
        )
        guard !current.isEmpty else { return (turns, 0) }
        let labels = YapMeetingSpeakerSession.labels(for: assignments, current: current)
        guard !labels.isEmpty else { return (turns, 0) }
        var changed = 0
        let settled = turns.map { turn -> YapTranscriptTurn in
            guard turn.sessionId == session, let label = labels[turn.id], turn.speaker != label else { return turn }
            var next = turn
            next.speaker = label
            changed += 1
            return next
        }
        return (settled, changed)
    }
}

public extension YapSharedStore {
    /// Calls one speaker of a meeting recorded here something else, in every turn of
    /// theirs. Returns how many turns were changed.
    @discardableResult
    func renameSpeaker(inMeetingID id: String, from old: String, to new: String) -> Int {
        guard let session = YapMeetingLibrary.sessionID(fromLocalID: id) else { return 0 }
        let result = YapMeetingSpeakers.renaming(loadTurns(), inSession: session, from: old, to: new)
        if result.changed > 0 { saveTurns(result.turns) }
        return result.changed
    }

    /// Gives a meeting's turns the speakers worked out when it stopped. The names are
    /// read from the turns as they are stored now and written in the same step, so a
    /// speaker named while the working out was going on keeps the name; a meeting that
    /// was deleted meanwhile has no turns, and nothing is written for it.
    ///
    /// There is no way to store names that were worked out earlier: they may be out of
    /// date by the time they get here.
    @discardableResult
    func settleSpeakers(_ assignments: [YapMobileSpeakerClusterer.Assignment], inSession session: UUID) -> Int {
        let result = YapMeetingSpeakers.settling(loadTurns(), assignments, inSession: session)
        if result.changed > 0 { saveTurns(result.turns) }
        return result.changed
    }
}
