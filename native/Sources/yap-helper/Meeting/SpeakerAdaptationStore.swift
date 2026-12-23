import Foundation
import NaturalLanguage

/// What Yap has learned about how one enrolled person sounds and talks.
///
/// Everything above `observations` is worked out from them, one per conversation, so forgetting a
/// conversation takes back exactly what it taught and hearing it twice teaches nothing new.
struct SpeakerAdaptationProfile: Codable, Equatable, Identifiable, Sendable {
    struct Voiceprint: Codable, Equatable, Sendable {
        var embedding: [Float]
        /// `wespeaker` or `campplus`. The two are never compared with each other.
        var backend: String
        var modelVersion: String
        /// 0…1: how much clean speech it was made from, and how sure the diarizer was.
        var quality: Double
    }

    struct RoomNoise: Codable, Equatable, Sendable {
        /// Noise floor in dBFS, to the nearest 5.
        var levelDB: Int
        var sessions: Int
    }

    struct PauseDistribution: Codable, Equatable, Sendable {
        /// Seconds between words inside a turn.
        var median: Double
        var p90: Double
        var count: Int
    }

    struct Acoustic: Codable, Equatable, Sendable {
        var nearFieldSNRMedian: Double? = nil
        var roomNoiseProfiles: [RoomNoise] = []
        /// Seconds heard on each channel (`mic`, `system`, `mixed`).
        var channelHistory: [String: Double] = [:]
        /// Words a minute while talking.
        var speakingRate: Double? = nil
        var pauseDistribution: PauseDistribution? = nil
    }

    struct Language: Codable, Equatable, Sendable {
        /// Language code → share of what they said.
        var languages: [String: Double] = [:]
        /// How often one turn is in another language than the turn before it, 0…1.
        var codeSwitchRate: Double = 0
    }

    struct Term: Codable, Equatable, Sendable {
        var text: String
        var count: Int
        /// 0…1: how clearly it was heard, and how often.
        var confidence: Double
        var sessions: Int
        var isPhrase: Bool
    }

    struct Style: Codable, Equatable, Sendable {
        enum Register: String, Codable, Sendable { case casual, neutral, formal }
        var register: Register? = nil
        /// Filler → times in a hundred words.
        var fillerRates: [String: Double] = [:]
        /// Mood → share of the turns that had one.
        var toneTags: [String: Double] = [:]
    }

    enum Consent: String, Codable, Sendable {
        /// The user named this person, or it is the user. Without it nothing is learned.
        case confirmedByUser
        case none
    }

    struct Provenance: Codable, Equatable, Sendable {
        var sourceSessions: [String] = []
        /// When the user last said who this is.
        var lastConfirmedAt: String? = nil
        var consent = Consent.none
    }

    /// What one conversation taught.
    struct Observation: Codable, Equatable, Sendable {
        struct TermCount: Codable, Equatable, Sendable {
            var text: String
            var count: Int
            var heardConfidence: Double
            var isPhrase = false
        }

        var sessionId: String
        var at: String
        var cleanSeconds: Double
        var words: Int
        var voiceprint: Voiceprint?
        var snr: Double?
        var noiseFloorDB: Double?
        var channels: [String: Double] = [:]
        var pauses: [Double] = []
        var languages: [String: Int] = [:]
        var languageSwitches: Int = 0
        var languageTurns: Int = 0
        var contractions: Int = 0
        var fillers: [String: Int] = [:]
        var tones: [String: Int] = [:]
        var terms: [TermCount] = []
    }

    /// The Voice ID profile this belongs to (`SpeakerVoiceprintStore.Entry.id`).
    var id: String
    var name: String
    var voiceprints: [Voiceprint] = []
    var acoustic = Acoustic()
    var language = Language()
    var lexicon: [Term] = []
    var style = Style()
    var provenance = Provenance()
    var observations: [Observation] = []

    static let maxObservations = 40
    static let maxVoiceprints = 8
    static let maxTerms = 200

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, voiceprints, acoustic, language, lexicon, style, provenance, observations
    }

    /// A part that is missing, or that another version wrote differently, is empty. The rest stays.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        voiceprints = (try? c.decode([Voiceprint].self, forKey: .voiceprints)) ?? []
        acoustic = (try? c.decode(Acoustic.self, forKey: .acoustic)) ?? Acoustic()
        language = (try? c.decode(Language.self, forKey: .language)) ?? Language()
        lexicon = (try? c.decode([Term].self, forKey: .lexicon)) ?? []
        style = (try? c.decode(Style.self, forKey: .style)) ?? Style()
        provenance = (try? c.decode(Provenance.self, forKey: .provenance)) ?? Provenance()
        observations = (try? c.decode([Observation].self, forKey: .observations)) ?? []
    }

    /// Takes one conversation in, in place of what the same one taught before.
    mutating func observe(_ observation: Observation) {
        observations.removeAll { $0.sessionId == observation.sessionId }
        observations.append(observation)
        observations.sort { $0.at != $1.at ? $0.at < $1.at : $0.sessionId < $1.sessionId }
        if observations.count > Self.maxObservations {
            observations.removeFirst(observations.count - Self.maxObservations)
        }
        rebuild()
    }

    mutating func rebuild() {
        func median(_ values: [Double]) -> Double? {
            values.isEmpty ? nil : values.sorted()[values.count / 2]
        }
        voiceprints = Array(observations.compactMap(\.voiceprint).sorted { $0.quality > $1.quality }.prefix(Self.maxVoiceprints))

        acoustic = Acoustic()
        acoustic.nearFieldSNRMedian = median(observations.compactMap(\.snr))
        let rooms = Dictionary(grouping: observations.compactMap(\.noiseFloorDB)) { Int(($0 / 5).rounded()) * 5 }
        acoustic.roomNoiseProfiles = rooms.keys.sorted().map { RoomNoise(levelDB: $0, sessions: rooms[$0]!.count) }
        for o in observations { acoustic.channelHistory.merge(o.channels, uniquingKeysWith: +) }
        let seconds = observations.reduce(0) { $0 + $1.cleanSeconds }
        let words = observations.reduce(0) { $0 + $1.words }
        acoustic.speakingRate = seconds > 0 && words > 0 ? Double(words) / seconds * 60 : nil
        let pauses = observations.flatMap(\.pauses).sorted()
        if !pauses.isEmpty {
            acoustic.pauseDistribution = PauseDistribution(
                median: pauses[pauses.count / 2], p90: pauses[min(pauses.count - 1, pauses.count * 9 / 10)],
                count: pauses.count)
        }

        language = Language()
        var languages: [String: Int] = [:]
        for o in observations { languages.merge(o.languages, uniquingKeysWith: +) }
        let spoken = languages.values.reduce(0, +)
        if spoken > 0 { language.languages = languages.mapValues { Double($0) / Double(spoken) } }
        let turns = observations.reduce(0) { $0 + $1.languageTurns }
        language.codeSwitchRate = turns > 1
            ? Double(observations.reduce(0) { $0 + $1.languageSwitches }) / Double(turns - 1) : 0

        var terms: [String: (text: String, count: Int, heard: Double, sessions: Int, isPhrase: Bool)] = [:]
        for o in observations {
            for t in o.terms {
                let key = t.text.lowercased()
                let old = terms[key] ?? (t.text, 0, 0, 0, t.isPhrase)
                terms[key] = (t.text, old.count + t.count, old.heard + t.heardConfidence * Double(t.count),
                              old.sessions + 1, t.isPhrase)
            }
        }
        lexicon = Array(terms.values.map { t in
            Term(text: t.text, count: t.count,
                 confidence: t.heard / Double(t.count) * Double(t.count) / Double(t.count + 1),
                 sessions: t.sessions, isPhrase: t.isPhrase)
        }.sorted { $0.count != $1.count ? $0.count > $1.count : $0.text < $1.text }.prefix(Self.maxTerms))

        style = Style()
        if words > 0 {
            var fillers: [String: Int] = [:]
            for o in observations { fillers.merge(o.fillers, uniquingKeysWith: +) }
            style.fillerRates = fillers.mapValues { Double($0) * 100 / Double(words) }
            let hums = style.fillerRates.values.reduce(0, +)
            let contracted = Double(observations.reduce(0) { $0 + $1.contractions }) * 100 / Double(words)
            if words >= 100 { style.register = hums + contracted >= 5 ? .casual : (hums + contracted < 1 ? .formal : .neutral) }
        }
        var tones: [String: Int] = [:]
        for o in observations { tones.merge(o.tones, uniquingKeysWith: +) }
        let toned = tones.values.reduce(0, +)
        if toned > 0 { style.toneTags = tones.mapValues { Double($0) / Double(toned) } }

        provenance.sourceSessions = observations.map(\.sessionId)
    }
}

/// `speaker-adaptation.json`, beside `voiceprints.json` and apart from every meeting (mode 0600).
/// `voiceprints.json` keeps its format: older versions of Yap read and write it too.
///
/// It learns only from people the user has named, and only from what was clearly theirs. A name an
/// agent gave, a `?` guess, the `Unknown` speaker and speech from across the room teach nothing.
struct SpeakerAdaptationStore {
    static let fileName = "speaker-adaptation.json"
    static let minPosterior: Float = 0.60
    /// Without a diarizer probability the voice itself has to match the profile this well.
    static let minVoiceCosine: Float = 0.68
    static let minCleanSeconds = 10.0
    static let minTurnSeconds = 1.0
    static let minTermConfidence = 0.85

    var root: URL = MeetingStore.rootDirectory

    private var url: URL { root.appendingPathComponent(Self.fileName) }

    /// Measured while the episode was open, by speaker or by turn.
    struct Heard: Sendable {
        var turnLevels: [String: AmbientSelfPolicy.TurnLevel] = [:]
        var fillers: [String: [String: Int]] = [:]
        var farField: [[Double]] = []
    }

    /// Who says that two profiles are one person. Only the user may.
    enum Confirmation: Equatable, Sendable {
        case user
        case agent(String)
    }

    // MARK: File

    func load() -> [SpeakerAdaptationProfile] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([SpeakerAdaptationProfile].self, from: data)) ?? []
    }

    private func change(_ body: (inout [SpeakerAdaptationProfile]) -> Void) {
        guard !TestDataGuard.refusesToTouch(url) else { return }
        MeetingStore.withSpeakerReviewLock {
            let before = load()
            // A file that is there and cannot be read is not written over.
            if before.isEmpty, let data = try? Data(contentsOf: url),
               (try? JSONDecoder().decode([SpeakerAdaptationProfile].self, from: data)) == nil { return }
            var profiles = before
            body(&profiles)
            guard profiles != before else { return }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            do {
                try AtomicFileWriter.write(encoder.encode(profiles.sorted { $0.id < $1.id }), to: url)
            } catch {
                Log.info("speaker-adaptation: could not save (\(error.localizedDescription))")
            }
        }
    }

    // MARK: Forgetting and merging

    /// Takes back all that these conversations taught, about everybody or about one person.
    func forget(sessionIds: Set<String>, of profileId: String? = nil) {
        guard !sessionIds.isEmpty, FileManager.default.fileExists(atPath: url.path) else { return }
        change { profiles in
            for i in profiles.indices where (profileId == nil || profiles[i].id == profileId)
                && profiles[i].observations.contains(where: { sessionIds.contains($0.sessionId) }) {
                profiles[i].observations.removeAll { sessionIds.contains($0.sessionId) }
                profiles[i].rebuild()
            }
        }
    }

    func delete(profileIds: Set<String>) {
        guard !profileIds.isEmpty, FileManager.default.fileExists(atPath: url.path) else { return }
        change { $0.removeAll { profileIds.contains($0.id) } }
    }

    /// Puts what is known of `drop` with `keep`. Refused, and nothing changed, unless the user
    /// said they are one person.
    @discardableResult
    func merge(keep: String, name: String, drop: String, confirmation: Confirmation) -> Bool {
        guard confirmation == .user, keep != drop else { return false }
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        change { profiles in
            guard let from = profiles.firstIndex(where: { $0.id == drop }) else { return }
            let dropped = profiles.remove(at: from)
            var kept = profiles.first { $0.id == keep } ?? SpeakerAdaptationProfile(id: keep, name: name)
            for observation in dropped.observations
            where !kept.observations.contains(where: { $0.sessionId == observation.sessionId }) {
                kept.observe(observation)
            }
            kept.provenance.consent = .confirmedByUser
            kept.provenance.lastConfirmedAt = ISO8601DateFormatter().string(from: Date())
            profiles.removeAll { $0.id == keep }
            profiles.append(kept)
        }
        return true
    }

    // MARK: Learning

    /// The turns of `speakerId` that may teach anything: theirs alone, close by, and not corrected.
    static func cleanTurns(
        of speakerId: String, in doc: MeetingTranscriptDocument, farField: [[Double]]
    ) -> [MeetingSegment] {
        doc.segments.filter { seg in
            let seconds = seg.end - seg.start
            return seg.speakerId == speakerId && !seg.isPeerMuted && !seg.isProvisional && seg.isSafeForAttribution
                && seg.excludedFromSpeakerID == nil && seconds >= minTurnSeconds
                && AmbientPresenceLog.overlap(seg.start, seg.end, with: farField) < 0.5 * seconds
        }
    }

    /// Whether a speaker of a finished transcript may teach the profile of `entry`.
    static func mayLearn(
        _ speaker: MeetingSpeaker, in doc: MeetingTranscriptDocument, entry: SpeakerVoiceprintStore.Entry
    ) -> Bool {
        guard speaker.id != AmbientDiarizationGuard.unknownSpeakerId, !speaker.id.hasPrefix("UNKNOWN-"),
              !doc.isMarkedUnknown(speaker.id), doc.activeSuggestion(for: speaker.id) == nil,
              !doc.mixedVoiceIDs.contains(speaker.id)
        else { return false }
        if let p = speaker.diarizerConfidence { return p >= minPosterior }
        guard let voice = SpeakerVoiceprintStore.unit(speaker.embedding), entry.hasVoiceprint else { return false }
        return SpeakerVoiceprintStore.profileScore(voice, entry) >= minVoiceCosine
    }

    /// Learns from one finished conversation. `userNamed`: speakers the user named in it.
    func learn(
        from doc: MeetingTranscriptDocument, heard: Heard, userNamed: Set<String>,
        enrolled: [SpeakerVoiceprintStore.Entry], now: Date = Date()
    ) {
        // As it is now: a name the user typed while the episode was closing may be a new profile.
        let entries = SpeakerVoiceprintStore.load(root: root).isEmpty ? enrolled : SpeakerVoiceprintStore.load(root: root)
        var lessons: [(entry: SpeakerVoiceprintStore.Entry, observation: SpeakerAdaptationProfile.Observation, named: Bool)] = []
        for speaker in doc.speakers {
            let label = doc.resolvedLabel(for: speaker.id)
            guard let entry = entries.first(where: { $0.name.caseInsensitiveCompare(label) == .orderedSame })
                    ?? (speaker.isYou ? SpeakerVoiceprintStore.selfEntry(in: entries) : nil),
                  Self.mayLearn(speaker, in: doc, entry: entry)
            else { continue }
            let turns = Self.cleanTurns(of: speaker.id, in: doc, farField: heard.farField)
            guard turns.reduce(0.0, { $0 + $1.end - $1.start }) >= Self.minCleanSeconds else { continue }
            lessons.append((entry, Self.observation(of: speaker, turns: turns, in: doc, heard: heard), userNamed.contains(speaker.id)))
        }
        guard !lessons.isEmpty else { return }
        let stamp = ISO8601DateFormatter().string(from: now)
        change { profiles in
            for (entry, observation, named) in lessons {
                var profile = profiles.first { $0.id == entry.id }
                    ?? SpeakerAdaptationProfile(id: entry.id, name: entry.name)
                if named || entry.isSelfProfile { profile.provenance.consent = .confirmedByUser }
                if named { profile.provenance.lastConfirmedAt = stamp }
                guard profile.provenance.consent == .confirmedByUser else { continue }
                profile.name = entry.name
                profile.observe(observation)
                profiles.removeAll { $0.id == entry.id }
                profiles.append(profile)
            }
        }
    }

    static func observation(
        of speaker: MeetingSpeaker, turns: [MeetingSegment], in doc: MeetingTranscriptDocument, heard: Heard
    ) -> SpeakerAdaptationProfile.Observation {
        let seconds = turns.reduce(0.0) { $0 + $1.end - $1.start }
        var out = SpeakerAdaptationProfile.Observation(
            sessionId: doc.id, at: doc.createdAt, cleanSeconds: seconds, words: 0)
        if let unit = SpeakerVoiceprintStore.unit(speaker.embedding) {
            out.voiceprint = .init(
                embedding: unit, backend: "wespeaker", modelVersion: SpeakerVoiceprintStore.currentModelVersion,
                quality: min(1, seconds / 30) * Double(speaker.diarizerConfidence ?? 0.8))
        }
        let levels = turns.compactMap { heard.turnLevels[$0.id] }
        if !levels.isEmpty {
            out.snr = Double(levels.map(\.snr).sorted()[levels.count / 2])
            out.noiseFloorDB = Double(levels.map(\.floorDB).sorted()[levels.count / 2])
        }
        out.fillers = heard.fillers[speaker.id] ?? [:]

        var terms: [String: (text: String, count: Int, heard: Double)] = [:]
        var phrases: [String: Int] = [:]
        var lastLanguage: String?
        let recognizer = NLLanguageRecognizer()
        for turn in turns {
            out.channels[turn.channel.rawValue, default: 0] += turn.end - turn.start
            out.words += turn.words.isEmpty ? turn.text.split(whereSeparator: \.isWhitespace).count : turn.words.count
            if let tone = turn.emotion { out.tones[tone, default: 0] += 1 }
            for (a, b) in zip(turn.words, turn.words.dropFirst()) where b.start - a.end >= 0.15 {
                out.pauses.append(((b.start - a.end) * 100).rounded() / 100)
            }

            var language = turn.words.compactMap(\.language).first
            if language == nil, turn.text.count >= 24 {
                recognizer.reset()
                recognizer.processString(turn.text)
                language = recognizer.dominantLanguage?.rawValue
            }
            if let language {
                out.languages[language, default: 0] += 1
                out.languageTurns += 1
                if let lastLanguage, lastLanguage != language { out.languageSwitches += 1 }
                lastLanguage = language
            }

            let spoken = turn.words.map { (text: $0.text.trimmingCharacters(in: .punctuationCharacters), word: $0) }
            for (text, word) in spoken {
                if text.contains("'") || text.contains("’") { out.contractions += 1 }
                guard Double(word.confidence) >= minTermConfidence, isLearnable(text) else { continue }
                let old = terms[text.lowercased()] ?? (text, 0, 0)
                terms[text.lowercased()] = (text, old.count + 1, old.heard + Double(word.confidence))
            }
            for i in spoken.indices.dropLast(2) {
                let run = spoken[i...(i + 2)]
                guard run.allSatisfy({ Double($0.word.confidence) >= minTermConfidence && $0.text.allSatisfy(\.isLetter) && !$0.text.isEmpty })
                else { continue }
                phrases[run.map { $0.text.lowercased() }.joined(separator: " "), default: 0] += 1
            }
        }
        out.pauses = Array(out.pauses.sorted().prefix(500))
        let topTerms: [SpeakerAdaptationProfile.Observation.TermCount] = terms.values
            .map { .init(text: $0.text, count: $0.count, heardConfidence: $0.heard / Double($0.count)) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.text < $1.text }
            .prefix(80)
            .map { $0 }
        let topPhrases: [SpeakerAdaptationProfile.Observation.TermCount] = phrases
            .filter { $0.value >= 3 }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(20)
            .map { .init(text: $0.key, count: $0.value, heardConfidence: minTermConfidence, isPhrase: true) }
        out.terms = topTerms + topPhrases
        return out
    }

    /// Words worth remembering: names and jargon. Never anything with a digit or a symbol in it.
    static func isLearnable(_ word: String) -> Bool {
        word.count >= 4 && word.allSatisfy(\.isLetter) && !Vocabulary.isEveryday(word)
    }

    // MARK: Correcting

    /// Spells doubtful words the way their speaker is known to say them. Only a word the
    /// recognizer was unsure of, that is no ordinary word, and that sounds like exactly one term
    /// this speaker has used in at least two conversations. Everything else stays as heard.
    func correct(_ doc: inout MeetingTranscriptDocument, enrolled: [SpeakerVoiceprintStore.Entry]) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let profiles = Dictionary(load().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        guard !profiles.isEmpty else { return }
        var terms: [String: [String]] = [:]
        for speaker in doc.speakers where doc.activeSuggestion(for: speaker.id) == nil
            && !doc.isMarkedUnknown(speaker.id) && speaker.id != AmbientDiarizationGuard.unknownSpeakerId {
            let label = doc.resolvedLabel(for: speaker.id)
            guard let entry = enrolled.first(where: { $0.name.caseInsensitiveCompare(label) == .orderedSame }),
                  let profile = profiles[entry.id]
            else { continue }
            terms[speaker.id] = profile.lexicon.filter { !$0.isPhrase && $0.count >= 3 && $0.sessions >= 2 && $0.confidence >= 0.6 }
                .map(\.text)
        }
        for i in doc.segments.indices where !doc.segments[i].isPeerMuted && !doc.segments[i].isOverlap {
            guard let known = terms[doc.segments[i].speakerId], !known.isEmpty else { continue }
            Self.correct(&doc.segments[i], terms: known)
        }
    }

    static let doubtfulWordConfidence: Float = 0.70

    static func correct(_ segment: inout MeetingSegment, terms: [String]) {
        var tokens = segment.text.split(whereSeparator: \.isWhitespace).map(String.init)
        // The text and its timed words must be the same words, or a fix could land on another.
        guard tokens.count == segment.words.count else { return }
        let known = Set(terms.map { $0.lowercased() })
        var changed = false
        for i in tokens.indices where segment.words[i].confidence < doubtfulWordConfidence {
            let bare = tokens[i].trimmingCharacters(in: .punctuationCharacters)
            guard isLearnable(bare), !known.contains(bare.lowercased()), let range = tokens[i].range(of: bare) else { continue }
            let alike = terms.filter { Vocabulary.looksLikeMishearing(bare, of: $0) }
            guard alike.count == 1 else { continue }
            tokens[i].replaceSubrange(range, with: alike[0])
            segment.words[i].text = tokens[i]
            changed = true
        }
        if changed { segment.text = tokens.joined(separator: " ") }
    }
}
