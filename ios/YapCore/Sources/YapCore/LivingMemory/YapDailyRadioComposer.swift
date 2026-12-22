import Foundation

// "Soundtrack of Your Day": an evening radio recap of at most 90 seconds, put together from
// the moments marked that day, a few seconds of laughter, and what was saved from the Share
// Sheet. This decides what is said and played, and in which order. It plays nothing itself.

// MARK: - What goes in

/// A Marked Moment, with the line that says what it was about.
public struct YapRadioMoment: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var timestamp: Date
    /// What was being said. Without it only the time is mentioned.
    public var title: String?

    public init(id: UUID = UUID(), timestamp: Date, title: String? = nil) {
        self.id = id
        self.timestamp = timestamp
        self.title = title
    }

    public init(bookmark: YapMomentBookmark, title: String? = nil) {
        self.init(id: bookmark.id, timestamp: bookmark.timestamp, title: title)
    }
}

/// A stretch of saved audio worth hearing again.
public struct YapRadioClip: Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case laughter
        case highlight
    }

    public let id: UUID
    public var kind: Kind
    /// Which recording it is in. Whoever plays the script knows how to find it.
    public var sourceID: String
    /// Where in that recording it starts.
    public var offsetSeconds: Double
    public var durationSeconds: Double
    public var timestamp: Date
    /// How sure the sound tagger was, 0 to 1. The surest clips are played.
    public var score: Double

    public init(
        id: UUID = UUID(),
        kind: Kind,
        sourceID: String,
        offsetSeconds: Double,
        durationSeconds: Double = YapDailyRadioComposer.clipSeconds,
        timestamp: Date,
        score: Double = 1
    ) {
        self.id = id
        self.kind = kind
        self.sourceID = sourceID
        self.offsetSeconds = offsetSeconds
        self.durationSeconds = durationSeconds
        self.timestamp = timestamp
        self.score = score
    }
}

/// Something saved from the Share Sheet.
public struct YapRadioSavedItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var savedAt: Date

    public init(id: UUID = UUID(), title: String, savedAt: Date) {
        self.id = id
        self.title = title
        self.savedAt = savedAt
    }
}

// MARK: - What comes out

public enum YapDailyRadioSegment: Equatable, Sendable {
    /// Words for the narrator.
    case narrationSegment(text: String, startSeconds: Double, seconds: Double)
    /// `seconds` of the recording `sourceID`, from `offsetSeconds` into it.
    case audioClipSegment(clipID: UUID, sourceID: String, offsetSeconds: Double, startSeconds: Double, seconds: Double)
    /// Words for the narrator about one saved item, which can be shown while they are read.
    case savedHighlightSegment(itemID: UUID, text: String, startSeconds: Double, seconds: Double)

    /// When it starts, counted from the start of the show.
    public var startSeconds: Double {
        switch self {
        case .narrationSegment(_, let start, _), .audioClipSegment(_, _, _, let start, _),
             .savedHighlightSegment(_, _, let start, _):
            return start
        }
    }

    public var seconds: Double {
        switch self {
        case .narrationSegment(_, _, let seconds), .audioClipSegment(_, _, _, _, let seconds),
             .savedHighlightSegment(_, _, _, let seconds):
            return seconds
        }
    }

    /// What the narrator reads. `nil` for a clip.
    public var spokenText: String? {
        switch self {
        case .narrationSegment(let text, _, _), .savedHighlightSegment(_, let text, _, _): return text
        case .audioClipSegment: return nil
        }
    }
}

public struct YapDailyRadioScript: Equatable, Sendable {
    public var day: Date
    /// The narrator the spoken lengths are estimated for.
    public var narratorVoice: String
    /// In playing order, back to back.
    public var segments: [YapDailyRadioSegment]
    public var isPrivacyLocked: Bool

    /// Nothing to play: a quiet day, or Privacy Lock.
    public var isEmpty: Bool { segments.isEmpty }

    public var totalSeconds: Double {
        segments.last.map { $0.startSeconds + $0.seconds } ?? 0
    }

    /// The script once Privacy Lock comes on: nothing of the day is left in it.
    public func redacted() -> YapDailyRadioScript {
        YapDailyRadioScript(day: day, narratorVoice: narratorVoice, segments: [], isPrivacyLocked: true)
    }
}

// MARK: - Composer

public enum YapDailyRadioComposer {
    /// No show is longer than this, whatever is asked for.
    public static let maxSeconds = 90.0
    /// The most that is played of one clip.
    public static let clipSeconds = 4.0
    public static let narratorVoice = "caramel-2"

    public static let momentLimit = 5
    public static let clipLimit = 4
    public static let savedLimit = 4

    /// A highlight clip this close to a Marked Moment is played right after it.
    static let momentClipWindow = 30.0
    /// Anything shorter is a click, not a laugh.
    static let shortestClip = 0.5
    static let titleLimit = 90

    /// The show for the calendar day `day` falls in.
    ///
    /// Marked moments come first, then laughter, then saved items, each oldest first. What
    /// no longer fits in the time is left out. The same day always gives the same script.
    /// With Privacy Lock on there is no show and nothing handed over is read.
    ///
    /// Narration is timed with an estimate on the slow side. A player that reads it more
    /// slowly still has to stop at `maxSeconds`.
    public static func compose(
        day: Date,
        moments: [YapRadioMoment],
        clips: [YapRadioClip],
        savedItems: [YapRadioSavedItem],
        privacyLockEnabled: Bool,
        budgetSeconds: Double = maxSeconds,
        calendar: Calendar = .current
    ) -> YapDailyRadioScript {
        var script = YapDailyRadioScript(
            day: day, narratorVoice: narratorVoice, segments: [], isPrivacyLocked: privacyLockEnabled
        )
        guard !privacyLockEnabled, budgetSeconds.isFinite else { return script }

        let moments = spread(
            moments
                .filter { calendar.isDate($0.timestamp, inSameDayAs: day) }
                .sorted { ($0.timestamp, $0.id.uuidString) < ($1.timestamp, $1.id.uuidString) },
            limit: momentLimit
        )
        let saved = spread(
            savedItems
                .filter { calendar.isDate($0.savedAt, inSameDayAs: day) }
                .filter { YapLivingMemoryText.line($0.title, limit: titleLimit) != nil }
                .sorted { ($0.savedAt, $0.id.uuidString) < ($1.savedAt, $1.id.uuidString) },
            limit: savedLimit
        )
        var remainingClips = usable(clips.filter { calendar.isDate($0.timestamp, inSameDayAs: day) })

        let weekday = YapLivingMemoryText.dateFormatter("EEEE", calendar: calendar).string(from: day)
        let clock = YapLivingMemoryText.dateFormatter("h:mm a", calendar: calendar)
        let signOff = Piece.narration("That was your \(weekday). Good night.")

        // The sign-off's time is set aside first, so there is always room to end properly.
        let limit = min(budgetSeconds, maxSeconds)
        var show = Show(limit: limit - signOff.seconds)
        guard show.add([.narration("Good evening. This is the soundtrack of your \(weekday).")]) else { return script }

        for moment in moments {
            let time = clock.string(from: moment.timestamp)
            let line = YapLivingMemoryText.line(moment.title, limit: titleLimit)
                .map { "At \(time), you marked this: \($0)" } ?? "At \(time), you marked a moment."
            guard show.add([.narration(line)]) else { continue }
            // Its own sound right behind it, when there is one.
            let near = remainingClips.indices
                .filter { remainingClips[$0].kind == .highlight }
                .map { (index: $0, distance: abs(remainingClips[$0].timestamp.timeIntervalSince(moment.timestamp))) }
                .filter { $0.distance <= momentClipWindow }
                .min { ($0.distance, $0.index) < ($1.distance, $1.index) }
            if let near, show.add([.clip(remainingClips[near.index])]) {
                remainingClips.remove(at: near.index)
            }
        }

        // Laughter goes ahead of other highlights, and is what the clips are introduced as.
        let laughter = remainingClips.filter { $0.kind == .laughter }.prefix(clipLimit)
        let others = remainingClips.filter { $0.kind == .highlight }.prefix(clipLimit - laughter.count)
        for (lead, group) in [("Here is what had you laughing.", laughter), ("And this is how it sounded.", others)] {
            var isIntroduced = false
            for clip in group.sorted(by: { ($0.timestamp, $0.id.uuidString) < ($1.timestamp, $1.id.uuidString) }) {
                if show.add((isIntroduced ? [] : [.narration(lead)]) + [.clip(clip)]) { isIntroduced = true }
            }
        }

        for item in saved {
            guard let title = YapLivingMemoryText.line(item.title, limit: titleLimit) else { continue }
            show.add([.saved(item.id, "You saved this for later: \(title)")])
        }

        // Only the greeting: a day with nothing in it has no show.
        guard show.segments.count > 1 else { return script }
        show.limit = limit
        show.add([signOff])
        script.segments = show.segments
        return script
    }

    /// How long the narrator takes for `text`, with the breath after it: 150 words a minute,
    /// or 14 characters a second where the words are long.
    static func narrationSeconds(_ text: String) -> Double {
        let words = Double(text.split(whereSeparator: \.isWhitespace).count)
        return max(words / 2.5, Double(text.count) / 14) + 0.4
    }

    /// The clips that can be played, surest first, without two of the same few seconds.
    private static func usable(_ clips: [YapRadioClip]) -> [YapRadioClip] {
        var kept: [YapRadioClip] = []
        let sound = clips.filter {
            $0.offsetSeconds.isFinite && $0.offsetSeconds >= 0 && $0.durationSeconds.isFinite
                && $0.durationSeconds >= shortestClip && $0.score.isFinite && !$0.sourceID.isEmpty
                && YapLivingMemoryText.fits($0.sourceID, bytes: YapLivingMemoryText.nameByteLimit)
        }
        for clip in sound.sorted(by: {
            ($1.score, $0.timestamp, $0.id.uuidString) < ($0.score, $1.timestamp, $1.id.uuidString)
        }) where !kept.contains(where: {
            $0.sourceID == clip.sourceID && abs($0.offsetSeconds - clip.offsetSeconds) < clipSeconds
        }) {
            kept.append(clip)
        }
        return kept
    }

    /// `limit` of `items`, evenly over all of them, so a busy day is not only its morning.
    private static func spread<Item>(_ items: [Item], limit: Int) -> [Item] {
        guard items.count > limit, limit > 1 else { return Array(items.prefix(limit)) }
        return (0..<limit).map { items[$0 * (items.count - 1) / (limit - 1)] }
    }

    private enum Piece {
        case narration(String)
        case clip(YapRadioClip)
        case saved(UUID, String)

        var seconds: Double {
            switch self {
            case .narration(let text), .saved(_, let text): return narrationSeconds(text)
            case .clip(let clip): return min(clip.durationSeconds, clipSeconds)
            }
        }

        func segment(at start: Double) -> YapDailyRadioSegment {
            switch self {
            case .narration(let text):
                return .narrationSegment(text: text, startSeconds: start, seconds: seconds)
            case .clip(let clip):
                return .audioClipSegment(
                    clipID: clip.id, sourceID: clip.sourceID, offsetSeconds: clip.offsetSeconds,
                    startSeconds: start, seconds: seconds
                )
            case .saved(let id, let text):
                return .savedHighlightSegment(itemID: id, text: text, startSeconds: start, seconds: seconds)
            }
        }
    }

    private struct Show {
        var limit: Double
        var segments: [YapDailyRadioSegment] = []
        private var elapsed = 0.0

        init(limit: Double) {
            self.limit = limit
        }

        /// Adds all of `pieces`, or none of them when they do not fit together.
        @discardableResult
        mutating func add(_ pieces: [Piece]) -> Bool {
            guard pieces.reduce(elapsed, { $0 + $1.seconds }) <= limit else { return false }
            for piece in pieces {
                segments.append(piece.segment(at: elapsed))
                elapsed += piece.seconds
            }
            return true
        }
    }
}
