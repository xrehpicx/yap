import Foundation

/// Who is speaking in Ambient Listening.
///
/// Told apart by voice as in a meeting (`YapMeetingSpeakerSession`), except that Ambient Listening
/// has no end at which everything could be gone over once more, so a turn keeps the label it gets.
/// After a long silence it starts over: "Speaker 1" of the morning is nobody in particular by the
/// afternoon, and one Catch-Up never reaches back past such a silence.
///
/// What the voices sounded like is in memory only, never saved, and gone when Ambient Listening ends
/// or Privacy Lock comes on, when the timeline is cleared, and when a person or every voice is forgotten.
public struct YapAmbientSpeakerSession: Sendable {
    /// Longer than the longest Catch-Up window.
    static let silenceThatStartsOver: TimeInterval = 20 * 60
    /// An utterance too short to have a voice is whoever spoke this shortly before.
    static let sameBreath: TimeInterval = 8
    /// Until this much of a voice was heard it is compared with the people Yap knows again.
    static let settledSeconds = 20.0

    private var clusterer: YapMobileSpeakerClusterer?
    private var names: [Int: String] = [:]
    private var last: (speaker: Int, label: String, at: Date)?

    public init() {}

    public var hasVoiceprints: Bool { !(clusterer?.isEmpty ?? true) }

    /// The label for the turn that is about to be written down, or nil when nobody can say.
    ///
    /// - Parameter recognize: who in People & Voices sounds like this, when it is clear. Asked with
    ///   the average of what was heard of the voice so far, and only for one of the speaker model's.
    public mutating func speaker(
        for voiceprint: YapVoiceprint?, turnID: UUID, at date: Date, recognize: ([Float]) -> String?
    ) -> String? {
        if let last, date.timeIntervalSince(last.at) > Self.silenceThatStartsOver { self = YapAmbientSpeakerSession() }
        guard let voiceprint else {
            guard let last, date.timeIntervalSince(last.at) <= Self.sameBreath else { return nil }
            self.last = (last.speaker, last.label, date)
            return last.label
        }
        // The speaker model was installed or removed meanwhile: its numbers mean something else.
        if clusterer?.engine != voiceprint.engine {
            clusterer = YapMobileSpeakerClusterer(engine: voiceprint.engine)
            names = [:]
        }
        guard let index = clusterer?.assign(voiceprint, turnID: turnID), let cluster = clusterer?.clusters[index] else { return nil }
        if voiceprint.engine == .neural, names[index] == nil, cluster.weight <= Self.settledSeconds || cluster.count % 10 == 0,
           let name = recognize(cluster.centroid).flatMap(YapSpeakerLabel.cleaned) {
            names[index] = name
        }
        let label = names[index] ?? YapSpeakerLabel.generated(index)
        last = (index, label, date)
        return label
    }

    /// Nothing was left of the turn, or it was deleted: its voice is not counted. With the last turn
    /// of a voice go its average and the name it was recognized by.
    public mutating func remove(turnID: UUID) {
        guard let gone = clusterer?.forget(turnID: turnID) else { return }
        names[gone] = nil
        if last?.speaker == gone { last = nil }
    }
}
