import Foundation

// One calm card before a meeting: what is still open with this person, a place or a link
// that came up lately, and when you last spoke.

// MARK: - What goes in

public struct YapDossierOpenLoop: Equatable, Sendable {
    public var text: String
    public var createdAt: Date
    /// Whoever it is with, by the names their voices or invitations carry.
    public var people: [String]
    public var isResolved: Bool

    public init(text: String, createdAt: Date, people: [String], isResolved: Bool = false) {
        self.text = text
        self.createdAt = createdAt
        self.people = people
        self.isResolved = isResolved
    }
}

/// Something saved from the Share Sheet that came up with somebody.
public struct YapDossierSavedItem: Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case place
        case reel
        case link
    }

    public let id: UUID
    public var kind: Kind
    public var title: String
    public var mentionedAt: Date
    public var people: [String]

    public init(id: UUID = UUID(), kind: Kind, title: String, mentionedAt: Date, people: [String]) {
        self.id = id
        self.kind = kind
        self.title = title
        self.mentionedAt = mentionedAt
        self.people = people
    }
}

public struct YapDossierConversation: Equatable, Sendable {
    public var date: Date
    public var participants: [String]
    public var summary: String

    public init(date: Date, participants: [String], summary: String) {
        self.date = date
        self.participants = participants
        self.summary = summary
    }
}

// MARK: - What comes out

public struct YapPersonDossier: Equatable, Sendable {
    public struct Interaction: Equatable, Sendable {
        public var date: Date
        /// `nil` when nothing was summed up.
        public var summary: String?
    }

    /// `nil` while Privacy Lock is on: who you are about to meet is hidden as well.
    public var personName: String?
    /// Newest first, at most `YapPersonDossierBuilder.openLoopLimit`.
    public var openLoops: [String]
    /// Newest first, at most `YapPersonDossierBuilder.mentionLimit`.
    public var recentMentions: [YapDossierSavedItem]
    public var lastInteraction: Interaction?
    public var isPrivacyLocked: Bool

    /// Nothing is known about them yet, so there is no card to show.
    public var isEmpty: Bool {
        openLoops.isEmpty && recentMentions.isEmpty && lastInteraction == nil
    }

    static let locked = YapPersonDossier(
        personName: nil, openLoops: [], recentMentions: [], lastInteraction: nil, isPrivacyLocked: true
    )

    /// The card once Privacy Lock comes on.
    public func redacted() -> YapPersonDossier { .locked }
}

// MARK: - Builder

public enum YapPersonDossierBuilder {
    public static let openLoopLimit = 3
    public static let mentionLimit = 2
    static let loopLimit = 120
    static let summaryLimit = 160
    static let titleLimit = 80

    /// The card for `personName`: the name on a voiceprint, or on an invitation.
    ///
    /// `nil` for a name Yap made up ("Speaker 2"), which could be anybody, and for a bare
    /// "Maya" when there is more than one Maya to choose from. Something far too long for a
    /// name is nobody's, here and in what is handed over. With Privacy Lock on, the
    /// card is a locked one and nothing handed over is read.
    public static func build(
        personName: String,
        openLoops: [YapDossierOpenLoop],
        savedItems: [YapDossierSavedItem],
        conversations: [YapDossierConversation],
        now: Date = Date(),
        privacyLockEnabled: Bool
    ) -> YapPersonDossier? {
        guard !privacyLockEnabled else { return .locked }
        guard isName(personName), let name = YapSpeakerLabel.cleaned(personName), !YapSpeakerLabel.isGenerated(name) else { return nil }

        let person = PersonMatcher(
            name: name,
            everyone: openLoops.flatMap(\.people) + savedItems.flatMap(\.people) + conversations.flatMap(\.participants)
        )
        guard !person.isAmbiguous else { return nil }

        var seenLoops = Set<String>()
        let loops = newestFirst(openLoops, by: \.createdAt)
            .filter { !$0.isResolved && $0.createdAt <= now && person.isAmong($0.people) }
            .compactMap { loop -> String? in
                // Made one line of first, whole, so the reader never sees a huge text.
                YapLivingMemoryText.line(loop.text, limit: YapLivingMemoryText.rawByteLimit)
                    .map { YapTurnIntentReader.line($0, limit: loopLimit) }
                    .flatMap { YapLivingMemoryText.line($0, limit: loopLimit) }
            }
            .filter { seenLoops.insert(YapLivingMemoryText.key($0)).inserted }

        var seenItems = Set<String>()
        let mentions = newestFirst(savedItems, by: \.mentionedAt)
            .filter { $0.mentionedAt <= now && person.isAmong($0.people) }
            .compactMap { item -> YapDossierSavedItem? in
                guard let title = YapLivingMemoryText.line(item.title, limit: titleLimit),
                      seenItems.insert(YapLivingMemoryText.key(title)).inserted else { return nil }
                var shown = item
                shown.title = title
                shown.people = item.people.filter(isName)
                return shown
            }

        let last = newestFirst(conversations, by: \.date)
            .first { $0.date <= now && person.isAmong($0.participants) }

        return YapPersonDossier(
            personName: name,
            openLoops: Array(loops.prefix(openLoopLimit)),
            recentMentions: Array(mentions.prefix(mentionLimit)),
            lastInteraction: last.map {
                .init(date: $0.date, summary: YapLivingMemoryText.line($0.summary, limit: summaryLimit))
            },
            isPrivacyLocked: false
        )
    }

    private static func isName(_ text: String) -> Bool {
        YapLivingMemoryText.fits(text, bytes: YapLivingMemoryText.nameByteLimit)
    }

    /// Newest first. What has the same date stays in the order it came in.
    private static func newestFirst<Item>(_ items: [Item], by date: KeyPath<Item, Date>) -> [Item] {
        items.enumerated()
            .sorted { ($1.element[keyPath: date], $0.offset) < ($0.element[keyPath: date], $1.offset) }
            .map(\.element)
    }

    /// Whether a name is this person's.
    ///
    /// "Maya" and "Maya Chen" are taken for one person only while nobody else called Maya
    /// is around. With a Maya Patel in the same data a bare "Maya" could be either, and
    /// one person's open loops must not turn up on another's card.
    private struct PersonMatcher {
        private let name: String
        private let first: String
        private let firstNameIsEnough: Bool

        /// Only a first name was asked for, and several people have it. What is filed under
        /// the bare name is no safer: it could be about any of them.
        var isAmbiguous: Bool { name == first && !firstNameIsEnough }

        init(name: String, everyone: [String]) {
            let key = YapLivingMemoryText.key(name)
            let first = Self.firstWord(key)
            let namesakes = Set((everyone.filter(isName).map(YapLivingMemoryText.key) + [key]).filter {
                $0 != first && Self.firstWord($0) == first
            })
            self.name = key
            self.first = first
            firstNameIsEnough = namesakes.count <= 1
        }

        func isAmong(_ people: [String]) -> Bool {
            people.contains { other in
                guard isName(other) else { return false }
                let key = YapLivingMemoryText.key(other)
                if key == name { return true }
                // One of the two has to be the bare first name.
                return firstNameIsEnough && Self.firstWord(key) == first && (key == first || name == first)
            }
        }

        private static func firstWord(_ key: String) -> String {
            key.split(separator: " ").first.map(String.init) ?? ""
        }
    }
}
