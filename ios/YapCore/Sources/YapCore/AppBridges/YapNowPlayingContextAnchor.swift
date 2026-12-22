import Foundation

// What was playing when a moment was marked ("Huberman Lab · 42:18"), the half minute before
// it, and whether playback should stop while the microphone is on.

public enum YapNowPlayingMediaKind: String, Codable, CaseIterable, Sendable {
    case podcast, music, audiobook, unknown

    public var label: String {
        switch self {
        case .podcast: return "Podcast"
        case .music: return "Music"
        case .audiobook: return "Audiobook"
        case .unknown: return "Now Playing"
        }
    }

    /// Someone talking: it would be transcribed with the speaker, and is worth quoting.
    public var isSpoken: Bool {
        self == .podcast || self == .audiobook
    }

    public init(from decoder: Decoder) throws {
        self = YapNowPlayingMediaKind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// A stretch of an episode, in seconds from its start.
public struct YapQuoteClipWindow: Codable, Equatable, Sendable {
    public let start: Double
    public let end: Double

    public static let length: Double = 30

    public var duration: Double { end - start }

    /// `[max(0, t - 30), t]`, with `t` no later than the end of the episode. A position that
    /// is not a number counts as the beginning.
    public init(endingAt position: Double, durationSeconds: Double? = nil, length: Double = YapQuoteClipWindow.length) {
        end = YapNowPlayingSnapshot.clamped(position, to: durationSeconds)
        start = max(0, end - max(0, length.isFinite ? length : Self.length))
    }

    /// "41:48–42:18".
    public var label: String {
        "\(YapNowPlayingSnapshot.timestamp(start))–\(YapNowPlayingSnapshot.timestamp(end))"
    }
}

/// What the system said was playing, at one instant.
public struct YapNowPlayingSnapshot: Codable, Equatable, Sendable {
    public let title: String
    /// The artist, the show, or an audiobook's author.
    public let artistOrShow: String
    public let mediaKind: YapNowPlayingMediaKind
    public let elapsedSeconds: Double
    /// `nil` when it is not known, as for a live stream.
    public let durationSeconds: Double?
    public let capturedAt: Date
    /// 1 at normal speed, 1.5 for a podcast played faster, 0 while paused.
    public let playbackRate: Double

    static let textLimit = 200
    static let labelLimit = 40

    public init(
        title: String,
        artistOrShow: String = "",
        mediaKind: YapNowPlayingMediaKind,
        elapsedSeconds: Double,
        durationSeconds: Double? = nil,
        capturedAt: Date,
        playbackRate: Double = 1
    ) {
        self.title = YapBridgeText.line(title, limit: Self.textLimit) ?? ""
        self.artistOrShow = YapBridgeText.line(artistOrShow, limit: Self.textLimit) ?? ""
        self.mediaKind = mediaKind
        let duration = durationSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.durationSeconds = duration
        self.elapsedSeconds = Self.clamped(elapsedSeconds, to: duration)
        self.capturedAt = capturedAt
        self.playbackRate = playbackRate.isFinite ? min(max(0, playbackRate), 4) : 1
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            title: try c.decode(String.self, forKey: .title),
            artistOrShow: try c.decodeIfPresent(String.self, forKey: .artistOrShow) ?? "",
            mediaKind: try c.decodeIfPresent(YapNowPlayingMediaKind.self, forKey: .mediaKind) ?? .unknown,
            elapsedSeconds: try c.decode(Double.self, forKey: .elapsedSeconds),
            durationSeconds: try c.decodeIfPresent(Double.self, forKey: .durationSeconds),
            capturedAt: try c.decode(Date.self, forKey: .capturedAt),
            playbackRate: try c.decodeIfPresent(Double.self, forKey: .playbackRate) ?? 1
        )
    }

    static func clamped(_ position: Double, to duration: Double?) -> Double {
        // A week: no episode is longer, and what is came from a broken clock.
        let end = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 604_800
        return position.isFinite ? min(max(0, position), end) : 0
    }

    /// "42:18", "1:02:09".
    static func timestamp(_ seconds: Double) -> String {
        YapLiveActivityFormat.elapsed(Int(clamped(seconds, to: nil).rounded(.down)))
    }

    /// Where playback was at `date`, going by the speed it had.
    public func elapsed(at date: Date) -> Double {
        Self.clamped(elapsedSeconds + date.timeIntervalSince(capturedAt) * playbackRate, to: durationSeconds)
    }

    /// The same thing playing, as it was at `date`.
    public func moved(to date: Date) -> YapNowPlayingSnapshot {
        YapNowPlayingSnapshot(
            title: title, artistOrShow: artistOrShow, mediaKind: mediaKind, elapsedSeconds: elapsed(at: date),
            durationSeconds: durationSeconds, capturedAt: date, playbackRate: playbackRate
        )
    }

    /// "Huberman Lab · 42:18". A podcast goes by its show, anything else by its title. Under
    /// Privacy Lock only what kind of thing it was: "Podcast · 42:18".
    public func label(isPrivacyLocked: Bool) -> String {
        let names = mediaKind == .podcast ? [artistOrShow, title] : [title, artistOrShow]
        let name = isPrivacyLocked ? nil : names.first { !$0.isEmpty }
        return "\(YapBridgeText.capped(name ?? mediaKind.label, at: Self.labelLimit)) · \(Self.timestamp(elapsedSeconds))"
    }

    /// The last 30 seconds of what was being said. `nil` for music, for something of unknown
    /// kind, and at the very beginning.
    public var quoteClip: YapQuoteClipWindow? {
        guard mediaKind.isSpoken, elapsedSeconds > 0 else { return nil }
        return YapQuoteClipWindow(endingAt: elapsedSeconds, durationSeconds: durationSeconds)
    }
}

// MARK: - Attached to a Moment

/// What was playing, pinned to a mark or to an Ambient card.
public struct YapNowPlayingContextAnchor: Codable, Equatable, Identifiable, Sendable {
    public enum Surface: String, Codable, Sendable {
        case markedMoment
        case ambientCard
    }

    /// The mark's id, or the id of the card's first turn, which names the card.
    public let momentID: UUID
    public let surface: Surface
    /// As it was at the mark, not at the moment the system was asked.
    public let snapshot: YapNowPlayingSnapshot

    public var id: UUID { momentID }

    /// A snapshot taken further than this from the moment says nothing about it.
    public static let reach: TimeInterval = YapAmbientTimeline.bookmarkSlack

    /// `nil` when the snapshot is from another time.
    public init?(bookmark: YapMomentBookmark, snapshot: YapNowPlayingSnapshot) {
        guard abs(bookmark.timestamp.timeIntervalSince(snapshot.capturedAt)) <= Self.reach else { return nil }
        momentID = bookmark.id
        surface = .markedMoment
        self.snapshot = snapshot.moved(to: bookmark.timestamp)
    }

    /// `nil` when nothing was playing while the card's turns were said.
    public init?(episode: YapAmbientEpisode, snapshot: YapNowPlayingSnapshot) {
        guard let first = episode.turns.first,
              snapshot.capturedAt >= episode.start.addingTimeInterval(-Self.reach),
              snapshot.capturedAt <= episode.end.addingTimeInterval(Self.reach) else { return nil }
        momentID = first.id
        surface = .ambientCard
        self.snapshot = snapshot
    }

    public var deepLinkURL: URL { YapMomentDeepLink.url(for: momentID) }
    public var quoteClip: YapQuoteClipWindow? { snapshot.quoteClip }

    public func label(isPrivacyLocked: Bool) -> String {
        snapshot.label(isPrivacyLocked: isPrivacyLocked)
    }
}

// MARK: - Playback While Dictating

/// Whether playback stops for a dictation. Speech always does, or it would be transcribed as
/// well. Music, and what cannot be told, only when it was asked for.
public struct YapNowPlayingDictationPolicy: Codable, Equatable, Sendable {
    public var pausesMusic: Bool

    public init(pausesMusic: Bool = false) {
        self.pausesMusic = pausesMusic
    }

    public func shouldPauseForDictation(_ kind: YapNowPlayingMediaKind) -> Bool {
        kind.isSpoken || pausesMusic
    }
}

/// Pauses playback for a dictation and starts it again afterwards: only what Yap paused, only
/// if it is still paused, and not when so long has gone by that it would come as a surprise.
public struct YapNowPlayingDictationCoordinator: Equatable, Sendable {
    public enum Command: Equatable, Sendable {
        case none, pause, resume
    }

    public static let resumeLimit: TimeInterval = 10 * 60

    public var policy: YapNowPlayingDictationPolicy
    /// When Yap paused playback, while it has yet to start it again.
    public private(set) var pausedAt: Date?

    public init(policy: YapNowPlayingDictationPolicy = YapNowPlayingDictationPolicy()) {
        self.policy = policy
    }

    /// - Parameter playing: what is playing right now; `nil` when nothing is.
    public mutating func dictationBegan(playing: YapNowPlayingMediaKind?, at now: Date) -> Command {
        // A second dictation before the first has ended changes nothing: playback is paused
        // already, and has been since the first.
        guard pausedAt == nil, let playing, policy.shouldPauseForDictation(playing) else { return .none }
        pausedAt = now
        return .pause
    }

    /// - Parameter isPlaying: playback is running again already, started by the user.
    public mutating func dictationEnded(isPlaying: Bool, at now: Date) -> Command {
        guard let since = pausedAt else { return .none }
        pausedAt = nil
        return !isPlaying && now.timeIntervalSince(since) <= Self.resumeLimit ? .resume : .none
    }

    /// The user paused, stopped or changed what is playing: it is theirs to start again.
    public mutating func userTookOver() {
        pausedAt = nil
    }
}
