import Foundation

// "Said around this": what was being said as a photo was taken, or while a clip was running.
//
// The words come from what Yap was already recording, a meeting or Ambient, and are matched to
// the photo by the clock. A clip that was taken silent, because the meeting had the microphone,
// has the meeting's words all the same. What the user said about the photo is its caption, and
// is never mixed in here.

public struct YapMomentTranscript: Equatable, Sendable {
    public struct Line: Identifiable, Equatable, Sendable {
        /// The turn it is from, and which phrase of it.
        public let id: String
        public let turnID: UUID
        public var speaker: String
        public var text: String
        /// Seconds from the photo, or from the clip's first frame. Negative is before it.
        public var offset: Double
        /// When the turn was heard.
        public var timestamp: Date
    }

    /// How far either side of a photo is looked.
    public static let window: TimeInterval = 30

    public var lines: [Line]
    /// The meeting the words are from. `nil` for Ambient.
    public var meetingId: UUID?
    /// The line said closest to the photo.
    public var focusedID: String?
    /// How long the clip is. `nil` for a photo.
    public var clipDuration: Double?

    /// What was said around `moment`. `nil`, and no card, when nothing was, under Privacy
    /// Lock, and for a moment that is locked itself.
    ///
    /// - Parameters:
    ///   - turns: everything heard, in any order.
    ///   - isUnlocked: the user has opened this locked moment with Face ID.
    public static func around(
        _ moment: YapVisualMoment,
        turns: [YapTranscriptTurn],
        privacyLockEnabled: Bool,
        isUnlocked: Bool = false,
        window: TimeInterval = window
    ) -> YapMomentTranscript? {
        guard !privacyLockEnabled, !moment.isLocked || isUnlocked else { return nil }
        let start = moment.capturedAt
        let duration = moment.video.map { max(0, $0.durationSeconds) }
        let from = start.addingTimeInterval(-window)
        let to = start.addingTimeInterval((duration ?? 0) + window)
        let near = turns
            .filter { turn in
                // Heard twice, by the Mac and by this iPhone: once is enough.
                turn.duplicateOfTurnID == nil && turn.timestamp >= from && turn.timestamp <= to
                    && turn.text.contains { !$0.isWhitespace }
            }
            .sorted { $0.timestamp != $1.timestamp ? $0.timestamp < $1.timestamp : $0.id.uuidString < $1.id.uuidString }
        // The meeting it was taken in, when that has anything to say. Otherwise whatever
        // was heard.
        let own = moment.meetingId.map { id in near.filter { $0.sessionId == id } } ?? []
        let picked = own.isEmpty ? near : own
        guard !picked.isEmpty else { return nil }

        var lines: [Line] = []
        for (index, turn) in picked.enumerated() {
            let offset = turn.timestamp.timeIntervalSince(start)
            guard duration != nil else {
                lines.append(line(turn, 0, turn.text, offset))
                continue
            }
            // A clip follows its words phrase by phrase. When each began is reckoned from how
            // fast people talk, and never runs into the next turn.
            let next = index + 1 < picked.count ? picked[index + 1].timestamp.timeIntervalSince(start) : .infinity
            var at = offset
            for (part, phrase) in phrases(of: turn.text).enumerated() {
                lines.append(line(turn, part, phrase, max(offset, min(at, next - 0.05))))
                at += Double(max(1, phrase.split(whereSeparator: \.isWhitespace).count)) / YapPlaybackTimeline.wordsPerSecond
            }
        }
        // For a clip the closest line is the one it opens on.
        let focused = lines.min { a, b in
            abs(a.offset) != abs(b.offset) ? abs(a.offset) < abs(b.offset) : a.offset < b.offset
        }
        return YapMomentTranscript(
            lines: lines, meetingId: own.isEmpty ? nil : moment.meetingId, focusedID: focused?.id, clipDuration: duration
        )
    }

    private static func line(_ turn: YapTranscriptTurn, _ part: Int, _ text: String, _ offset: Double) -> Line {
        Line(
            id: "\(turn.id.uuidString)#\(part)", turnID: turn.id, speaker: turn.speaker,
            text: text.trimmingCharacters(in: .whitespacesAndNewlines), offset: offset, timestamp: turn.timestamp
        )
    }

    /// The line being said `seconds` into the clip: the last one that has begun. `nil` before
    /// the first.
    public func activeID(at seconds: Double) -> String? {
        lines.last { $0.offset <= seconds + 0.05 }?.id
    }

    /// Where in the clip a line can be gone to. `nil` for one said before it began or after it
    /// ended, and for a photo.
    public func seekTime(for line: Line) -> Double? {
        guard let clipDuration, line.offset > -1, line.offset < clipDuration else { return nil }
        return max(0, line.offset)
    }

    /// The marks along the clip, from 0 to 1.
    public var markers: [(id: String, position: Double)] {
        guard let clipDuration, clipDuration > 0 else { return [] }
        return lines.compactMap { line in seekTime(for: line).map { (line.id, $0 / clipDuration) } }
    }

    /// The sentences of a turn, and the parts of a long one between its commas.
    static func phrases(of text: String) -> [String] {
        var phrases: [String] = []
        var current: [Substring] = []
        for word in text.split(whereSeparator: \.isWhitespace) {
            current.append(word)
            let ends = word.last.map { ".!?…".contains($0) } ?? false
            let pauses = word.last.map { ",;:—".contains($0) } ?? false
            if ends || (pauses && current.count >= 6) || current.count >= 14 {
                phrases.append(current.joined(separator: " "))
                current = []
            }
        }
        if !current.isEmpty { phrases.append(current.joined(separator: " ")) }
        return phrases
    }
}

// MARK: - Zoom

/// Where a double tap on a photo leads.
public enum YapViewerZoom {
    /// How far a tap on no text zooms in.
    public static let plainScale = 2.5
    public static let maximumScale = 8.0

    /// The part of the photo to bring to the width of the screen: the block of text under the
    /// tap. `nil` when there is none there, and the tap zooms in by `plainScale`.
    ///
    /// - Parameter lines: the lines of text in the photo.
    public static func block(at tap: YapPagePoint, lines: [YapRedactionRect]) -> YapRedactionRect? {
        func room(_ line: YapRedactionRect) -> YapRedactionRect {
            let pad = line.height * 0.6
            return YapRedactionRect(x: line.x - pad, y: line.y - pad, width: line.width + 2 * pad, height: line.height + 2 * pad)
        }
        guard let first = lines.firstIndex(where: { room($0).contains(tap) }) else { return nil }
        // The lines above and below that are close and of much the same size are one block.
        var block = lines[first]
        var left = lines.enumerated().filter { $0.offset != first }.map(\.element)
        var grew = true
        while grew {
            grew = false
            left.removeAll { line in
                let gap = max(line.y - block.maxY, block.y - line.maxY)
                let sharesWidth = min(line.maxX, block.maxX) > max(line.x, block.x)
                guard sharesWidth, gap < max(line.height, lines[first].height) * 1.1,
                      line.height < lines[first].height * 2.2, line.height > lines[first].height / 2.2 else { return false }
                block = block.union(line)
                grew = true
                return true
            }
        }
        return block.clamped
    }

    /// How much to zoom in, over the photo fitted to the screen, for `block` to fill the
    /// width with a little room at its sides.
    ///
    /// - Parameter fittedWidth: how much of the screen's width the fitted photo takes, 0 to 1.
    public static func scale(for block: YapRedactionRect, fittedWidth: Double) -> Double {
        guard block.width > 0, fittedWidth > 0 else { return plainScale }
        let scale = 0.94 / (block.width * fittedWidth)
        // Text as wide as the photo already is where it should be: a tap still has to do
        // something.
        return scale < 1.15 ? plainScale : min(scale, maximumScale)
    }
}
