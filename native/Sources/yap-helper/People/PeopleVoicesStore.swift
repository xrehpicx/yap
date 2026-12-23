import Foundation

/// What People & Voices remembers beside the Voice IDs: whether Yap's guesses were right, and when
/// it last brought up unnamed voices. One private file next to `voiceprints.json`, replaced whole.
struct PeopleVoicesStore {
    static let fileName = "people-voices.json"
    /// More answers than this are not kept; the oldest go.
    static let answerLimit = 4_000

    /// What the user said about one guess. Who was guessed is kept by id, never by name.
    struct Answer: Codable, Equatable, Sendable {
        var profileId: String
        var wasRight: Bool
        var at: Date
    }

    struct Content: Codable, Equatable, Sendable {
        /// By `<session>:<speaker>`: a voice has one answer, the latest.
        var answers: [String: Answer] = [:]
        var reminder = YapSortReminderState()
    }

    var root: URL = MeetingStore.rootDirectory
    var now: () -> Date = Date.init

    private var file: AtomicProtectedStore<Content>? {
        guard !TestDataGuard.refusesToTouch(root) else { return nil }
        return try? AtomicProtectedStore(directory: root, fileName: Self.fileName, maximumBytes: 4 * 1024 * 1024)
    }

    func load() -> Content { (try? file?.load().value) ?? Content() }

    /// Nothing the user asked for depends on this file, so one that cannot be written is let be.
    @discardableResult
    func change(_ body: (inout Content) -> Void) -> Content {
        let written = try? file?.update { value in
            var content = value ?? Content()
            body(&content)
            if content.answers.count > Self.answerLimit {
                let old = content.answers.sorted { $0.value.at < $1.value.at }.prefix(content.answers.count - Self.answerLimit)
                for (key, _) in old { content.answers[key] = nil }
            }
            return content
        }
        return written?.value ?? load()
    }

    /// Yap had guessed `name` and the user has answered: with the same name, another, or nobody's.
    func note(_ name: String, answeredWith answer: String?, voice: String) {
        guard let profile = SpeakerVoiceprintStore.load(root: root)
            .first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { return }
        note(profileId: profile.id, wasRight: answer?.caseInsensitiveCompare(name) == .orderedSame, voice: voice)
    }

    func note(profileId: String, wasRight: Bool, voice: String) {
        let at = now()
        change { $0.answers[voice] = Answer(profileId: profileId, wasRight: wasRight, at: at) }
    }

    static func record(of profileId: String, in content: Content) -> YapRecognitionRecord {
        YapRecognitionRecord(answers: content.answers.values.filter { $0.profileId == profileId }
            .sorted { $0.at < $1.at }.map(\.wasRight))
    }

    func forget(profileId: String) {
        change { content in content.answers = content.answers.filter { $0.value.profileId != profileId } }
    }

    /// Answers about voices of these conversations.
    func forget(sessionIds: Set<String>) {
        func isTheirs(_ voice: String) -> Bool { sessionIds.contains(String(voice.prefix { $0 != ":" })) }
        guard load().answers.keys.contains(where: isTheirs) else { return }
        change { content in content.answers = content.answers.filter { !isTheirs($0.key) } }
    }

    func merge(_ dropped: String, into kept: String) {
        change { content in
            for (key, answer) in content.answers where answer.profileId == dropped { content.answers[key]?.profileId = kept }
        }
    }
}
