import Foundation

// Song stamps: the song that was playing, on the Ambient timeline, found without a word.
//
//   Hear        the sound tagger (CED-Tiny) says there is music, and for how long
//   Ask         `YapMusicStampCoordinator.consider`: whether to look the song up now
//   Look up     the app runs one ShazamKit match, and hands back what it found
//   Stamp       `YapMusicStampCoordinator.finish`: a card, or nothing for a song just stamped
//   Place       `YapSongStampTimeline`: the Ambient moment a card belongs to
//
// ShazamKit asks Apple's servers, so this is off until the user turns it on, never runs
// under Privacy Lock, and asks at most once in 90 seconds whatever comes of it.

// MARK: - What Comes In

/// A stretch of music as the sound tagger hears it, up to `detectedAt`.
public struct YapMusicDetectionSpan: Equatable, Sendable {
    /// How sure the tagger is, 0 to 1.
    public var musicConfidence: Double
    /// How long there has been music without a break.
    public var continuousMusicSeconds: Double
    public var detectedAt: Date
    /// Seconds into the Ambient session.
    public var offsetSeconds: Double

    public init(
        musicConfidence: Double,
        continuousMusicSeconds: Double,
        detectedAt: Date,
        offsetSeconds: Double = 0
    ) {
        self.musicConfidence = musicConfidence
        self.continuousMusicSeconds = continuousMusicSeconds
        self.detectedAt = detectedAt
        self.offsetSeconds = offsetSeconds.isFinite ? max(0, offsetSeconds) : 0
    }
}

/// The two switches a lookup depends on, as they are right now.
public struct YapMusicStampPolicy: Equatable, Sendable {
    /// The user turned song stamps on. Off until they do.
    public var isOptedIn: Bool
    public var isPrivacyLocked: Bool

    public init(isOptedIn: Bool = false, isPrivacyLocked: Bool = false) {
        self.isOptedIn = isOptedIn
        self.isPrivacyLocked = isPrivacyLocked
    }

    /// The lock is named first: it is the reason that matters when both hold.
    var refusal: YapMusicStampCoordinator.Refusal? {
        if isPrivacyLocked { return .privacyLock }
        if !isOptedIn { return .notOptedIn }
        return nil
    }
}

/// What ShazamKit said the song is.
public struct YapSongMatch: Equatable, Sendable {
    public var title: String
    public var artist: String
    public var album: String?
    public var appleMusicURL: URL?

    public init(title: String, artist: String, album: String? = nil, appleMusicURL: URL? = nil) {
        self.title = title
        self.artist = artist
        self.album = album
        self.appleMusicURL = appleMusicURL
    }
}

// MARK: - Card

/// One song on the Ambient timeline.
public struct YapSongStampCard: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let title: String
    public let artist: String
    public let album: String?
    /// Only ever an `https` link to Apple Music.
    public let appleMusicURL: URL?
    /// When the song was heard, not when the answer came.
    public let stampedAt: Date
    /// Seconds into the Ambient session when it was heard.
    public let offsetSeconds: Double

    /// `nil` without a title.
    public init?(
        id: UUID = UUID(),
        title: String,
        artist: String,
        album: String? = nil,
        appleMusicURL: URL? = nil,
        stampedAt: Date,
        offsetSeconds: Double = 0
    ) {
        let title = Self.flat(title)
        guard !title.isEmpty else { return nil }
        self.id = id
        self.title = title
        self.artist = Self.flat(artist)
        self.album = album.map(Self.flat).flatMap { $0.isEmpty ? nil : $0 }
        self.appleMusicURL = appleMusicURL.flatMap { Self.isAppleMusic($0) ? $0 : nil }
        self.stampedAt = stampedAt
        self.offsetSeconds = offsetSeconds.isFinite ? max(0, offsetSeconds) : 0
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, artist, album, appleMusicURL, stampedAt, offsetSeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let card = YapSongStampCard(
            id: try c.decode(UUID.self, forKey: .id),
            title: try c.decode(String.self, forKey: .title),
            artist: (try? c.decodeIfPresent(String.self, forKey: .artist)) ?? "",
            album: try? c.decodeIfPresent(String.self, forKey: .album),
            appleMusicURL: try? c.decodeIfPresent(URL.self, forKey: .appleMusicURL),
            stampedAt: try c.decode(Date.self, forKey: .stampedAt),
            offsetSeconds: (try? c.decodeIfPresent(Double.self, forKey: .offsetSeconds)) ?? 0
        ) else {
            throw DecodingError.dataCorruptedError(forKey: .title, in: c, debugDescription: "A song without a title")
        }
        self = card
    }

    /// Searches Spotify for the song. A search, because ShazamKit has no Spotify link.
    public var spotifySearchURL: URL? {
        let query = artist.isEmpty ? title : "\(title) \(artist)"
        // Everything but the unreserved characters, so a "/" or "?" in a title stays in it.
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "https://open.spotify.com/search/\(encoded)")
    }

    /// The id of its row in the timeline, beside `visual-<id>` and `mark-<id>`.
    public var timelineItemID: String {
        "song-" + id.uuidString
    }

    /// The day it is filed under, `yyyy-MM-dd`.
    public func dayKey(calendar: Calendar = .current) -> String {
        YapVibesDates.dayKey(for: stampedAt, calendar: calendar)
    }

    /// The same for the same song, however its title is capitalised, accented or punctuated.
    /// The album is left out: a single and the album it is on are one song.
    public var songKey: String {
        Self.key(title) + "|" + Self.key(artist)
    }

    private static func key(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        let words = folded.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        // A title of punctuation alone ("???") is still a title.
        return words.isEmpty ? folded : words
    }

    private static func flat(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func isAppleMusic(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        return host == "music.apple.com" || host == "itunes.apple.com"
    }
}

// MARK: - Coordinator

/// Decides when a song is looked up, and what becomes of the answer. It holds no
/// microphone and no network: the app runs the lookup it is told to and brings back the
/// result. Not safe to share between threads by itself.
public struct YapMusicStampCoordinator: Equatable, Sendable {
    /// Music shorter than this is a jingle or a passing car.
    public static let minimumMusicSeconds = 5.0
    /// From one lookup to the next, whether or not the first found anything.
    public static let cooldown: TimeInterval = 90
    /// A song stamped this recently is not stamped again.
    public static let duplicateWindow: TimeInterval = 15 * 60
    /// Below this the tagger itself does not call it music (`YapSoundEvents`).
    public static let minimumConfidence = 0.36

    /// Why there is no lookup, or why an answer was thrown away.
    public enum Refusal: String, Equatable, Sendable, CaseIterable {
        case privacyLock = "privacy_lock"
        case notOptedIn = "not_opted_in"
        case notMusic = "not_music"
        case tooShort = "too_short"
        case lookupUnderWay = "lookup_under_way"
        case coolingDown = "cooling_down"
        /// The answer is to a lookup that was cancelled or replaced.
        case stale
    }

    /// One ShazamKit match to run.
    public struct Lookup: Equatable, Sendable, Identifiable {
        public let id: UUID
        public let heardAt: Date
        public let offsetSeconds: Double
    }

    public enum Decision: Equatable, Sendable {
        case lookUp(Lookup)
        case hold(Refusal)
    }

    public enum Outcome: Equatable, Sendable {
        case stamped(YapSongStampCard)
        /// The song is on the timeline already, as this card.
        case duplicate(of: YapSongStampCard)
        case noMatch
        case discarded(Refusal)
    }

    public private(set) var pending: Lookup?
    public private(set) var lastLookupAt: Date?
    /// The songs stamped within the last `duplicateWindow`.
    public private(set) var recentCards: [YapSongStampCard]

    /// - Parameters:
    ///   - lastLookupAt: from before Yap was last closed, so opening it again is not a way
    ///     round the cooldown.
    ///   - recentCards: the cards last put on the timeline.
    public init(lastLookupAt: Date? = nil, recentCards: [YapSongStampCard] = []) {
        self.lastLookupAt = lastLookupAt
        self.recentCards = recentCards
    }

    /// The tagger heard music. `.lookUp` is said once, and starts the cooldown there and
    /// then: a lookup that fails costs as much as one that does not.
    public mutating func consider(_ span: YapMusicDetectionSpan, policy: YapMusicStampPolicy) -> Decision {
        if let refusal = policy.refusal {
            // An answer still to come is to a question that may no longer be asked.
            pending = nil
            return .hold(refusal)
        }
        guard span.musicConfidence.isFinite, span.musicConfidence >= Self.minimumConfidence else {
            return .hold(.notMusic)
        }
        guard span.continuousMusicSeconds.isFinite, span.continuousMusicSeconds >= Self.minimumMusicSeconds else {
            return .hold(.tooShort)
        }
        if let lastLookupAt, Self.isWithin(Self.cooldown, lastLookupAt, span.detectedAt) {
            return .hold(pending == nil ? .coolingDown : .lookupUnderWay)
        }
        // A lookup nobody answered in a whole cooldown is given up on here.
        let lookup = Lookup(id: UUID(), heardAt: span.detectedAt, offsetSeconds: span.offsetSeconds)
        pending = lookup
        lastLookupAt = span.detectedAt
        return .lookUp(lookup)
    }

    /// The lookup is done: `match` is what it found, or `nil`. The switches are asked again,
    /// because Privacy Lock may have come on while it ran.
    public mutating func finish(
        _ lookupID: UUID,
        match: YapSongMatch?,
        policy: YapMusicStampPolicy
    ) -> Outcome {
        guard let lookup = pending, lookup.id == lookupID else { return .discarded(.stale) }
        pending = nil
        if let refusal = policy.refusal { return .discarded(refusal) }
        guard let match, let card = YapSongStampCard(
            title: match.title,
            artist: match.artist,
            album: match.album,
            appleMusicURL: match.appleMusicURL,
            stampedAt: lookup.heardAt,
            offsetSeconds: lookup.offsetSeconds
        ) else { return .noMatch }

        recentCards.removeAll { !Self.isWithin(Self.duplicateWindow, $0.stampedAt, card.stampedAt) }
        if let earlier = recentCards.first(where: { $0.songKey == card.songKey }) {
            return .duplicate(of: earlier)
        }
        recentCards.append(card)
        return .stamped(card)
    }

    /// Ambient Listening stopped, or a switch went off: whatever is still being looked up
    /// is not wanted. The cooldown goes on.
    public mutating func cancelPending() {
        pending = nil
    }

    /// Less than `window` apart, in either order: spans can come a little out of order, and
    /// a clock set back an hour must not hold lookups up for an hour.
    private static func isWithin(_ window: TimeInterval, _ a: Date, _ b: Date) -> Bool {
        abs(b.timeIntervalSince(a)) < window
    }
}

// MARK: - On the Timeline

/// A card and the Ambient moment it was heard in.
public struct YapSongStampPlacement: Identifiable, Equatable, Sendable {
    public var card: YapSongStampCard
    /// `YapAmbientEpisode.id`. `nil` for music with nobody talking: the card is a row alone.
    public var episodeID: String?
    /// Seconds into that moment, or into the session for a card alone.
    public var offsetSeconds: Double

    public var id: String { card.timelineItemID }
}

public enum YapSongStampTimeline {
    /// Each card with the moment it was heard in, oldest first. A song a little before or
    /// after a moment belongs to it, as a mark does (`YapAmbientTimeline.bookmarkSlack`).
    public static func place(
        _ cards: [YapSongStampCard],
        in episodes: [YapAmbientEpisode]
    ) -> [YapSongStampPlacement] {
        cards.sorted { $0.stampedAt < $1.stampedAt }.map { card in
            let nearest = episodes
                .map { (episode: $0, distance: distance(from: card.stampedAt, to: $0)) }
                .filter { $0.distance <= YapAmbientTimeline.bookmarkSlack }
                .min { $0.distance < $1.distance }?
                .episode
            guard let nearest else {
                return YapSongStampPlacement(card: card, episodeID: nil, offsetSeconds: card.offsetSeconds)
            }
            let into = card.stampedAt.timeIntervalSince(nearest.start)
            return YapSongStampPlacement(
                card: card,
                episodeID: nearest.id,
                offsetSeconds: min(max(0, into), nearest.durationSeconds)
            )
        }
    }

    /// How far `date` is outside the moment. 0 inside it.
    private static func distance(from date: Date, to episode: YapAmbientEpisode) -> TimeInterval {
        max(0, episode.start.timeIntervalSince(date), date.timeIntervalSince(episode.end))
    }
}
