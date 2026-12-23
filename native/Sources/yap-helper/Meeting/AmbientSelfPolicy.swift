import Accelerate
import CoreGraphics
import Foundation

// MARK: - Is anyone at this Mac?

/// Whether somebody is at this Mac, from input idle time, the lock screen and the display.
struct AmbientUserPresence: Equatable, Sendable {
    var idleSeconds: Double
    var screenLocked: Bool
    var displayAsleep: Bool

    /// No keyboard, mouse or trackpad for this long means the Mac is on its own.
    static let unattendedIdleSeconds: Double = 15 * 60
    static let active = AmbientUserPresence(idleSeconds: 0, screenLocked: false, displayAsleep: false)

    var isUnattended: Bool {
        screenLocked || displayAsleep || !(idleSeconds < Self.unattendedIdleSeconds)
    }

    static func current() -> AmbientUserPresence {
        // kCGAnyInputEventType
        let idle = CGEventType(rawValue: ~0).map {
            CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0)
        } ?? 0
        return AmbientUserPresence(
            idleSeconds: idle,
            screenLocked: !PhoneSyncPasteTarget.sessionUnlocked(CGSessionCopyCurrentDictionary() as? [String: Any]),
            displayAsleep: CGDisplayIsAsleep(CGMainDisplayID()) != 0)
    }
}

/// What an Ambient episode knows about its own audio, as `[start, end]` spans on the episode
/// clock. Saved with the transcript so a later Voice ID pass judges it by the same facts.
struct AmbientPresenceLog: Codable, Equatable, Sendable {
    /// Captured while nobody was at the Mac.
    var unattended: [[Double]] = []
    /// Turns that barely rose above the room: a television or somebody across the room.
    var farField: [[Double]] = []

    static func overlap(_ start: Double, _ end: Double, with spans: [[Double]]) -> Double {
        let inside = spans.reduce(0.0) { total, span in
            guard span.count == 2 else { return total }
            return total + max(0, min(end, span[1]) - max(start, span[0]))
        }
        return min(max(0, end - start), inside)
    }
}

// MARK: - What one voice has to show

struct AmbientSelfEvidence: Equatable, Sendable {
    enum Presence: Equatable, Sendable {
        case attended
        case unattended
        /// Recorded before Yap kept track.
        case unknown
    }

    var presence: Presence
    /// Speech in the room that nobody talked over. The Mac's own playback never counts.
    var localSeconds: Double
    var nearFieldSeconds: Double
    var systemSeconds: Double = 0
    /// How much of `localSeconds` was heard while nobody was at the Mac.
    var unattendedSeconds: Double = 0

    static func bySpeaker(
        in segments: [MeetingSegment], log: AmbientPresenceLog?
    ) -> [String: AmbientSelfEvidence] {
        struct Tally { var local = 0.0, near = 0.0, unattended = 0.0, system = 0.0 }
        var tallies: [String: Tally] = [:]
        let contested = segments.filter { $0.isOverlap && !$0.isPeerMuted && $0.channel != .system }
        for seg in segments where !seg.isPeerMuted && !seg.isProvisional {
            let seconds = max(0, seg.end - seg.start)
            var t = tallies[seg.speakerId] ?? Tally()
            if seg.channel == .system {
                t.system += seconds
            } else if !seg.isOverlap || !contested.contains(where: {
                // Talking over the Mac's own playback is still clean speech.
                $0.speakerId != seg.speakerId && $0.start < seg.end && $0.end > seg.start
            }) {
                t.local += seconds
                t.near += seconds - AmbientPresenceLog.overlap(seg.start, seg.end, with: log?.farField ?? [])
                t.unattended += AmbientPresenceLog.overlap(seg.start, seg.end, with: log?.unattended ?? [])
            }
            tallies[seg.speakerId] = t
        }
        return tallies.mapValues { t in
            let attended = t.local - t.unattended
            let presence: Presence
            if log == nil {
                presence = .unknown
            } else if t.unattended > 0, attended < max(AmbientSelfPolicy.minConfirmSeconds, t.unattended) {
                presence = .unattended
            } else {
                presence = .attended
            }
            return AmbientSelfEvidence(
                presence: presence, localSeconds: t.local, nearFieldSeconds: t.near, systemSeconds: t.system,
                unattendedSeconds: t.unattended)
        }
    }
}

// MARK: - Policy

/// When Ambient may call a voice "you".
///
/// An always-on microphone hears televisions, visitors and the hallway, usually with only one
/// enrolled profile to compare against: yours. A weak best match means nothing there, so "you"
/// needs a voice that fits the profile as a whole, enough clean speech, and somebody at the Mac.
/// Other people's names and recorded meetings keep the ordinary Voice ID rules.
enum AmbientSelfPolicy {
    enum Tier: Equatable { case none, unsure, confident }

    static let minGuessSeconds: Double = 2
    static let minConfirmSeconds: Double = 4
    /// Less speech than this still gives an unsteady embedding, so it must match more closely.
    static let settledSeconds: Double = 8
    static let shortSpeechPenalty: Float = 0.04

    static let guessCosine: Float = 0.58
    static let confirmCosine: Float = 0.68
    /// Nobody else is enrolled, so there is no runner-up to prove the match against.
    static let confirmCosineWithoutRival: Float = 0.72
    static let unattendedConfirmCosine: Float = 0.80
    /// A voice confirmed with somebody at the Mac keeps the name down to here, so it doesn't flicker.
    static let retainCosine: Float = 0.60
    /// Speech heard while nobody was at the Mac joins your speaker only when it is this close to it.
    static let unattendedStitchCosine: Float = 0.72

    /// How far individual samples may lift the score above the profile's centroid.
    static let sampleLift: Float = 0.04
    static let withoutBestSampleSlack: Float = 0.04
    /// Speech closer to the room's noise floor than this is far-field.
    static let nearFieldSNR: Float = 15

    /// The profile score, held to what the profile says as a whole. Single samples lift it only
    /// slightly above the centroid, and the match must survive taking the best sample away: one
    /// noisy clip drags a small profile's centroid along with it.
    static func anchoredScore(_ unit: [Float], _ entry: SpeakerVoiceprintStore.Entry) -> Float {
        let score = SpeakerVoiceprintStore.profileScore(unit, entry)
        guard entry.centroid.count == unit.count else { return score }
        var anchor = SpeakerVoiceprintStore.cosine(unit, entry.centroid)
        let samples = entry.samples.filter { $0.embedding.count == unit.count }
        if samples.count >= 2,
           let best = samples.indices.max(by: {
               SpeakerVoiceprintStore.cosine(unit, samples[$0].embedding)
                   < SpeakerVoiceprintStore.cosine(unit, samples[$1].embedding)
           })
        {
            var rest = samples
            rest.remove(at: best)
            let without = SpeakerVoiceprintStore.cosine(unit, SpeakerVoiceprintStore.recomputeCentroid(from: rest))
            anchor = min(anchor, without + withoutBestSampleSlack)
        }
        return min(score, anchor + sampleLift)
    }

    static func tier(
        score: Float, hasRival: Bool, sensitivity: SpeakerMatchSensitivity, evidence: AmbientSelfEvidence
    ) -> Tier {
        guard evidence.localSeconds >= minGuessSeconds, evidence.systemSeconds <= evidence.localSeconds
        else { return .none }
        if evidence.presence == .unattended {
            return isUnmistakable(score: score, evidence: evidence) ? .confident : .none
        }
        var bar = max(sensitivity.confidentCosine, hasRival ? confirmCosine : confirmCosineWithoutRival)
        if evidence.localSeconds < settledSeconds { bar += shortSpeechPenalty }
        if evidence.localSeconds >= minConfirmSeconds, score >= bar { return .confident }
        guard evidence.presence == .attended else { return .none }
        return score >= max(sensitivity.unsureFloorCosine, guessCosine) ? .unsure : .none
    }

    /// What it takes to be you while nobody is at the Mac: to get the name, to keep it, and to
    /// join a speaker that already has it.
    static func isUnmistakable(score: Float, evidence: AmbientSelfEvidence) -> Bool {
        score >= unattendedConfirmCosine && evidence.nearFieldSeconds >= settledSeconds
            && evidence.systemSeconds <= evidence.localSeconds
    }

    /// Whether a voice Ambient itself called "you" earlier in the episode may keep the name.
    static func retains(
        _ embedding: [Float]?, profile: SpeakerVoiceprintStore.Entry?, evidence: AmbientSelfEvidence?
    ) -> Bool {
        guard let embedding, let profile, profile.hasVoiceprint else {
            return evidence?.presence == .attended // Nothing left to compare.
        }
        let unit = SpeakerVoiceprintStore.normalize(embedding)
        guard !unit.isEmpty, let evidence, evidence.systemSeconds <= evidence.localSeconds else { return false }
        let score = anchoredScore(unit, profile)
        return evidence.presence == .unattended
            ? isUnmistakable(score: score, evidence: evidence) : score >= retainCosine
    }

    /// Whether another voice in the episode may be folded into the speaker called you. Speech
    /// heard with somebody at the Mac follows the ordinary stitching rules; anything heard while
    /// nobody was there must be you by its own evidence, not by joining a speaker that already is.
    static func mayJoinYou(
        voice: [Float]?, yours: [Float]?, profile: SpeakerVoiceprintStore.Entry?, evidence: AmbientSelfEvidence?
    ) -> Bool {
        guard let evidence else { return false }
        guard evidence.unattendedSeconds > 0 else { return true }
        guard let unit = SpeakerVoiceprintStore.unit(voice), let mine = SpeakerVoiceprintStore.unit(yours) else { return false }
        let toYou = SpeakerVoiceprintStore.cosine(unit, mine)
        guard toYou >= unattendedStitchCosine else { return false }
        let score = profile.flatMap { $0.hasVoiceprint ? anchoredScore(unit, $0) : nil } ?? toYou
        return isUnmistakable(score: score, evidence: evidence)
    }

    // MARK: Far-field speech

    /// Turns of one slice that barely rise above its noise floor, in slice seconds.
    static func farFieldSpans(in segments: [MeetingSegment], samples: [Float], sampleRate: Double = 16_000) -> [[Double]] {
        turnLevels(in: segments, samples: samples, sampleRate: sampleRate)
            .filter { $0.snr < nearFieldSNR }.map { [$0.start, $0.end] }
    }

    struct TurnLevel: Equatable, Sendable {
        var segmentId: String
        var start: Double
        var end: Double
        /// Decibels above the noise floor of the slice.
        var snr: Float
        /// That noise floor, in dBFS.
        var floorDB: Float
    }

    /// How loud each microphone turn of one slice is against the room around it.
    static func turnLevels(in segments: [MeetingSegment], samples: [Float], sampleRate: Double = 16_000) -> [TurnLevel] {
        let frame = Int(sampleRate * 0.05)
        guard samples.count >= frame else { return [] }
        let levels: [Float] = samples.withUnsafeBufferPointer { buffer in
            stride(from: 0, through: samples.count - frame, by: frame).map { offset in
                var rms: Float = 0
                vDSP_rmsqv(buffer.baseAddress! + offset, 1, &rms, vDSP_Length(frame))
                return rms
            }
        }
        let floor = max(1e-4, levels.sorted()[levels.count / 10])
        return segments.compactMap { seg in
            guard !seg.isPeerMuted, seg.channel != .system, seg.end > seg.start else { return nil }
            let lo = max(0, Int(seg.start * sampleRate) / frame)
            let hi = min(levels.count, Int((seg.end * sampleRate / Double(frame)).rounded(.up)))
            guard lo < hi else { return nil }
            let power = levels[lo..<hi].reduce(Float(0)) { $0 + $1 * $1 } / Float(hi - lo)
            let snr = 20 * log10(max(1e-6, power.squareRoot()) / floor)
            return TurnLevel(
                segmentId: seg.id, start: seg.start, end: seg.end, snr: snr, floorDB: 20 * log10(floor))
        }
    }

    // MARK: The microphone is not a person

    /// While the Mac plays audio a slice has two channels, and in a call the microphone channel
    /// is you. In Ambient it is whoever is in the room, so a channel never names you: only Voice
    /// ID or the user does.
    static func resolveMicChannel(in doc: inout MeetingTranscriptDocument) {
        for id in doc.speakers.filter({ $0.isYou || $0.id == "YOU" }).map(\.id) {
            unname(id, as: id == "YOU" ? localMicSpeakerId : id, in: &doc)
        }
        if doc.segments.contains(where: { $0.speakerId == "YOU" }) { unname("YOU", as: localMicSpeakerId, in: &doc) }
    }

    static let localMicSpeakerId = "MIC_00"

    private static func unname(_ id: String, as newId: String, in doc: inout MeetingTranscriptDocument) {
        let label = "Speaker"
        for i in doc.speakers.indices where doc.speakers[i].id == id {
            doc.speakers[i].id = newId
            doc.speakers[i].displayName = label
            doc.speakers[i].isYou = false
        }
        for i in doc.segments.indices where doc.segments[i].speakerId == id && !doc.segments[i].isPeerMuted {
            doc.segments[i].speakerId = newId
            doc.segments[i].speakerLabel = label
            for w in doc.segments[i].words.indices { doc.segments[i].words[w].speakerId = newId }
        }
    }
}

/// The speakers Ambient itself (not the user) called "you" in one open episode.
final class AmbientAutoSelfLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Set<String> = []
    private var guessStorage: Set<String> = []

    /// Speakers currently shown with your name and a `?`.
    var guesses: Set<String> {
        get { lock.lock(); defer { lock.unlock() }; return guessStorage }
        set { lock.lock(); guessStorage = newValue; lock.unlock() }
    }

    var ids: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return storage
    }

    func insert(_ id: String) {
        lock.lock(); storage.insert(id); lock.unlock()
    }

    @discardableResult
    func remove(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return storage.remove(id) != nil
    }
}
