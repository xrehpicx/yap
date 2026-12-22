import Foundation

// "Chapters Follow the Room": a chapter starts where the room changed (it went quiet,
// somebody knocked, the music stopped), not in the middle of a sentence. Boundaries can be
// dragged, and every line of the summary plays the five seconds it came from.

// MARK: - Source Tape

/// The five seconds of audio behind one line of a summary.
public struct YapSourceTapeClip: Codable, Equatable, Hashable, Sendable {
    public enum Anchoring: String, Codable, Sendable {
        /// The moment is in the middle of the clip.
        case centered
        /// The clip starts at the moment.
        case start
    }

    public static let lengthSeconds: Double = 5
    static let maxRecordingIDBytes = 256
    /// A saved duration is often rounded: a moment this far past it is still the last one.
    static let endTolerance: Double = 1

    public let recordingID: String
    /// The moment the line is about.
    public let offsetSeconds: Double
    public let span: YapTapeSpan

    public var startSeconds: Double { span.startSeconds }
    public var endSeconds: Double { span.endSeconds }

    /// Five seconds around, or from, `offset`, moved to fit inside the recording. Shorter
    /// only when the whole recording is. `nil` for a moment the recording does not have.
    ///
    /// - Parameter totalDuration: `nil` while it is still being recorded.
    public init?(
        recordingID: String, offset: Double, anchoring: Anchoring = .centered, totalDuration: Double? = nil
    ) {
        let total = totalDuration ?? YapTapeTime.maxTimelineSeconds
        guard Self.isRecordingID(recordingID), YapTapeTime.isValid(offset), YapTapeTime.isValid(total), total > 0,
              offset <= total + Self.endTolerance else { return nil }
        let wanted = anchoring == .centered ? offset - Self.lengthSeconds / 2 : offset
        let start = max(0, min(wanted, total - Self.lengthSeconds))
        guard let span = YapTapeSpan(startSeconds: start, endSeconds: min(total, start + Self.lengthSeconds)) else { return nil }
        self.recordingID = recordingID
        self.offsetSeconds = min(offset, total)
        self.span = span
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        recordingID = try c.decode(String.self, forKey: .recordingID)
        offsetSeconds = try c.decode(Double.self, forKey: .offsetSeconds)
        span = try c.decode(YapTapeSpan.self, forKey: .span)
        guard Self.isRecordingID(recordingID), YapTapeTime.isValid(offsetSeconds),
              span.durationSeconds <= Self.lengthSeconds + 0.001,
              offsetSeconds >= span.startSeconds - 0.001, offsetSeconds <= span.endSeconds + 0.001 else {
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath, debugDescription: "Not a source clip"))
        }
    }

    static func isRecordingID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= maxRecordingIDBytes
    }

    private enum CodingKeys: String, CodingKey {
        case recordingID, offsetSeconds, span
    }
}

// MARK: - Room Cues

/// Something the room did that a chapter can start at.
public struct YapRoomCue: Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case silence
        case knock
        case applause
        case roomToneShift
        case musicOn
        case musicOff
    }

    public let kind: Kind
    public let span: YapTapeSpan

    /// `nil` for broken times, and for a silence too short to be a pause between topics.
    public init?(kind: Kind, startSeconds: Double, endSeconds: Double) {
        guard let span = YapTapeSpan(startSeconds: startSeconds, endSeconds: endSeconds) else { return nil }
        if kind == .silence, span.durationSeconds < YapRoomChapterEngine.minSilenceSeconds { return nil }
        self.kind = kind
        self.span = span
    }

    /// Where a chapter starts for this cue: after a silence or the applause, at everything else.
    ///
    /// Any point of a silence is a clean cut, so one that ends out of reach is cut as late
    /// as `radius` allows. `nil` when the cue is out of reach.
    func snapPoint(near candidate: Double, radius: Double) -> Double? {
        let point: Double
        switch kind {
        case .silence:
            guard span.startSeconds <= candidate + radius, span.endSeconds >= candidate - radius else { return nil }
            point = min(span.endSeconds, candidate + radius)
        case .applause:
            point = span.endSeconds
        case .knock, .roomToneShift, .musicOn, .musicOff:
            point = span.startSeconds
        }
        return abs(point - candidate) <= radius ? point : nil
    }
}

// MARK: - Chapters

/// Where the words say a new topic may start.
public struct YapTopicShift: Equatable, Sendable {
    public var atSeconds: Double
    public var title: String

    public init(atSeconds: Double, title: String) {
        self.atSeconds = atSeconds
        self.title = title
    }
}

/// One line of a chapter's summary, and the audio it came from.
public struct YapChapterHighlight: Codable, Equatable, Identifiable, Sendable {
    static let maxTextBytes = 2_000

    public let id: UUID
    public let text: String
    public let source: YapSourceTapeClip

    /// `nil` for a text that is longer than a line of a summary can be.
    public init?(id: UUID = UUID(), text: String, source: YapSourceTapeClip) {
        guard text.utf8.count <= Self.maxTextBytes else { return nil }
        self.id = id
        self.text = text
        self.source = source
    }

    /// Checked like a new one: a file can be damaged.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let highlight = YapChapterHighlight(
            id: try c.decode(UUID.self, forKey: .id),
            text: try c.decode(String.self, forKey: .text),
            source: try c.decode(YapSourceTapeClip.self, forKey: .source)
        ) else {
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath, debugDescription: "Not a highlight"))
        }
        self = highlight
    }

    private enum CodingKeys: String, CodingKey {
        case id, text, source
    }
}

public struct YapRoomChapter: Codable, Equatable, Identifiable, Sendable {
    static let maxTitleBytes = 500
    static let maxHighlights = 400

    public let id: UUID
    public let title: String
    public internal(set) var startSeconds: Double
    public internal(set) var endSeconds: Double
    /// What the start of the chapter was snapped to. `nil` when nothing was near enough.
    public internal(set) var snappedTo: YapRoomCue.Kind?
    /// The start was put there by hand.
    public internal(set) var isUserPlaced: Bool
    /// In the order they were said.
    public internal(set) var highlights: [YapChapterHighlight]

    /// `nil` when the times are not two moments of a recording in order (NaN, infinite,
    /// negative, inverted, past the longest recording there is), when the title is too long,
    /// or when there are too many highlights.
    public init?(
        id: UUID = UUID(), title: String, startSeconds: Double, endSeconds: Double,
        snappedTo: YapRoomCue.Kind? = nil, isUserPlaced: Bool = false, highlights: [YapChapterHighlight] = []
    ) {
        guard YapTapeTime.isValid(startSeconds), YapTapeTime.isValid(endSeconds), startSeconds <= endSeconds,
              title.utf8.count <= Self.maxTitleBytes, highlights.count <= Self.maxHighlights else { return nil }
        self.id = id
        self.title = title
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.snappedTo = snappedTo
        self.isUserPlaced = isUserPlaced
        self.highlights = highlights
    }

    /// Checked like a new one: a file can be damaged.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func broken(_ what: String) -> DecodingError {
            .dataCorrupted(.init(codingPath: c.codingPath, debugDescription: what))
        }
        // Counted before they are read.
        if let count = try c.nestedUnkeyedContainer(forKey: .highlights).count, count > Self.maxHighlights {
            throw broken("Too many highlights")
        }
        guard let chapter = YapRoomChapter(
            id: try c.decode(UUID.self, forKey: .id),
            title: try c.decode(String.self, forKey: .title),
            startSeconds: try c.decode(Double.self, forKey: .startSeconds),
            endSeconds: try c.decode(Double.self, forKey: .endSeconds),
            snappedTo: try c.decodeIfPresent(YapRoomCue.Kind.self, forKey: .snappedTo),
            isUserPlaced: try c.decode(Bool.self, forKey: .isUserPlaced),
            highlights: try c.decode([YapChapterHighlight].self, forKey: .highlights)
        ) else { throw broken("Not a chapter") }
        self = chapter
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, startSeconds, endSeconds, snappedTo, isUserPlaced, highlights
    }

    /// As much of a title as a chapter can have.
    static func fitting(_ title: String) -> String {
        guard title.utf8.count > maxTitleBytes else { return title }
        var out = "", bytes = 0
        for character in title {
            bytes += character.utf8.count
            guard bytes <= maxTitleBytes else { break }
            out.append(character)
        }
        return out
    }
}

/// Makes the chapters and keeps them. Everything here takes the locks: with one on, or not
/// known to be off, no chapter, title, highlight or time comes out.
public enum YapRoomChapterEngine {
    public static let minSilenceSeconds: Double = 3.5
    public static let defaultSnapRadius: Double = 8
    public static let defaultMinChapterDuration: Double = 30
    /// Two songs this close together are one stretch of music.
    static let musicGapSeconds: Double = 2
    static let maxChapters = 200
    static let maxHighlights = YapRoomChapter.maxHighlights

    // MARK: Hearing the Room

    /// The pauses between the stretches of speech, and before the first and after the last.
    public static func silences(
        betweenSpeech speech: [YapTapeSpan], totalDuration: Double, minimum: Double = minSilenceSeconds, locks: YapTapeLocks
    ) -> [YapRoomCue] {
        guard locks.isOpen, YapTapeTime.isValid(totalDuration), minimum.isFinite else { return [] }
        var cues: [YapRoomCue] = []
        var quietSince = 0.0
        func add(until end: Double) {
            guard end - quietSince >= max(minimum, minSilenceSeconds),
                  let cue = YapRoomCue(kind: .silence, startSeconds: quietSince, endSeconds: end) else { return }
            cues.append(cue)
        }
        for span in speech.sorted(by: { $0.startSeconds < $1.startSeconds }) where span.startSeconds < totalDuration {
            add(until: span.startSeconds)
            quietSince = max(quietSince, span.endSeconds)
        }
        add(until: totalDuration)
        return cues
    }

    /// Where the music came on and where it went off.
    public static func musicTransitions(_ music: [YapTapeSpan], locks: YapTapeLocks) -> [YapRoomCue] {
        guard locks.isOpen else { return [] }
        var merged: [(start: Double, end: Double)] = []
        for span in music.sorted(by: { $0.startSeconds < $1.startSeconds }) {
            if let last = merged.last, span.startSeconds - last.end <= musicGapSeconds {
                merged[merged.count - 1].end = max(last.end, span.endSeconds)
            } else {
                merged.append((span.startSeconds, span.endSeconds))
            }
        }
        // A transition is a moment. The tenth of a second only makes it a span.
        return merged.flatMap { stretch in
            [YapRoomCue(kind: .musicOn, startSeconds: stretch.start, endSeconds: stretch.start + 0.1),
             YapRoomCue(kind: .musicOff, startSeconds: stretch.end, endSeconds: stretch.end + 0.1)].compactMap { $0 }
        }
    }

    // MARK: Making Chapters

    /// The nearest thing the room did within `radius` of `candidate`. `nil` while locked: when
    /// the room went quiet or somebody knocked is something that was heard, too.
    public static func snap(
        _ candidate: Double, to cues: [YapRoomCue], radius: Double = defaultSnapRadius, locks: YapTapeLocks
    ) -> (seconds: Double, kind: YapRoomCue.Kind)? {
        guard locks.isOpen, YapTapeTime.isValid(candidate), radius.isFinite, radius >= 0 else { return nil }
        return cues
            .compactMap { cue in cue.snapPoint(near: candidate, radius: radius).map { (seconds: $0, kind: cue.kind) } }
            .min { abs($0.seconds - candidate) < abs($1.seconds - candidate) }
    }

    /// Chapters from the first second to the last, without holes. A topic shift too close to
    /// the chapter before it, or to the end, does not get one of its own. None while locked.
    public static func chapters(
        shifts: [YapTopicShift],
        cues: [YapRoomCue],
        totalDuration: Double,
        openingTitle: String = "",
        minChapterDuration: Double = defaultMinChapterDuration,
        snapRadius: Double = defaultSnapRadius,
        locks: YapTapeLocks
    ) -> [YapRoomChapter] {
        guard locks.isOpen, YapTapeTime.isValid(totalDuration), totalDuration > 0,
              minChapterDuration.isFinite, minChapterDuration >= 0 else { return [] }
        var starts: [(seconds: Double, title: String, kind: YapRoomCue.Kind?)] = [(0, openingTitle, nil)]
        let sound = shifts
            .filter { YapTapeTime.isValid($0.atSeconds) && $0.atSeconds < totalDuration }
            .sorted { $0.atSeconds < $1.atSeconds }
        for shift in sound {
            // What the recording opens with names the first chapter.
            if shift.atSeconds == 0 {
                starts[0].title = shift.title
                continue
            }
            let snapped = snap(shift.atSeconds, to: cues, radius: snapRadius, locks: locks)
            let seconds = snapped?.seconds ?? shift.atSeconds
            guard let last = starts.last, seconds > last.seconds, seconds < totalDuration,
                  seconds - last.seconds >= minChapterDuration,
                  totalDuration - seconds >= minChapterDuration,
                  starts.count < maxChapters else { continue }
            starts.append((seconds, shift.title, snapped?.kind))
        }
        return starts.enumerated().compactMap { index, start in
            YapRoomChapter(
                title: YapRoomChapter.fitting(start.title),
                startSeconds: start.seconds,
                endSeconds: index + 1 < starts.count ? starts[index + 1].seconds : totalDuration,
                snappedTo: start.kind
            )
        }
    }

    /// Files each highlight under the chapter its moment is in. Nothing comes back while locked.
    public static func filing(
        _ highlights: [YapChapterHighlight], into chapters: [YapRoomChapter], locks: YapTapeLocks
    ) -> [YapRoomChapter] {
        guard locks.isOpen, !chapters.isEmpty else { return [] }
        var out = chapters
        for index in out.indices { out[index].highlights = [] }
        for highlight in highlights.sorted(by: { $0.source.offsetSeconds < $1.source.offsetSeconds }).prefix(maxHighlights) {
            let home = out.lastIndex { $0.startSeconds <= highlight.source.offsetSeconds } ?? 0
            out[home].highlights.append(highlight)
        }
        return out
    }
}

// MARK: - Dragging a Boundary

public extension Array where Element == YapRoomChapter {
    /// The chapters with the start of `chapterIndex` dragged to `seconds`: the boundary it
    /// shares with the chapter before it. Dragged too far it stops where one of the two would
    /// get shorter than `minChapterDuration`. Highlights go to the chapter they are now in.
    ///
    /// `nil`, and nothing moves, while locked, for the first chapter (it starts at 0), a number
    /// that is not a time, chapters that do not fit `[0, totalDuration]`, and two chapters that are
    /// together too short to both keep the minimum.
    func movingBoundary(
        chapterIndex: Int, to seconds: Double, minChapterDuration: Double, totalDuration: Double, locks: YapTapeLocks
    ) -> [YapRoomChapter]? {
        guard locks.isOpen, chapterIndex > 0, chapterIndex < count, seconds.isFinite,
              minChapterDuration.isFinite, minChapterDuration > 0,
              isOnTimeline(totalDuration) else { return nil }
        let lowest = self[chapterIndex - 1].startSeconds + minChapterDuration
        let highest = self[chapterIndex].endSeconds - minChapterDuration
        guard lowest <= highest else { return nil }
        let boundary = Swift.min(Swift.max(seconds, lowest), highest)
        var out = self
        out[chapterIndex - 1].endSeconds = boundary
        out[chapterIndex].startSeconds = boundary
        out[chapterIndex].snappedTo = nil
        out[chapterIndex].isUserPlaced = true
        let both = self[chapterIndex - 1].highlights + self[chapterIndex].highlights
        out[chapterIndex - 1].highlights = both.filter { $0.source.offsetSeconds < boundary }
        out[chapterIndex].highlights = both.filter { $0.source.offsetSeconds >= boundary }
        // More than a chapter can be saved with.
        guard out[(chapterIndex - 1)...chapterIndex].allSatisfy({ $0.highlights.count <= YapRoomChapter.maxHighlights }) else {
            return nil
        }
        return out
    }

    /// `movingBoundary`, in place. Returns whether the drag was taken.
    @discardableResult
    mutating func moveBoundary(
        chapterIndex: Int, to seconds: Double, minChapterDuration: Double, totalDuration: Double, locks: YapTapeLocks
    ) -> Bool {
        guard let moved = movingBoundary(
            chapterIndex: chapterIndex, to: seconds, minChapterDuration: minChapterDuration, totalDuration: totalDuration,
            locks: locks
        ) else { return false }
        self = moved
        return true
    }

    /// In order, touching, and inside the recording.
    private func isOnTimeline(_ totalDuration: Double) -> Bool {
        guard YapTapeTime.isValid(totalDuration), let first, let last,
              YapTapeTime.isValid(first.startSeconds), last.endSeconds <= totalDuration else { return false }
        return allSatisfy { YapTapeTime.isValid($0.endSeconds) && $0.endSeconds > $0.startSeconds }
            && zip(self, dropFirst()).allSatisfy { $0.endSeconds == $1.startSeconds }
    }
}
