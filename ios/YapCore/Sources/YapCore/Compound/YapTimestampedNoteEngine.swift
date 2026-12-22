import Foundation

// Notes That Remember When: every line of a meeting's notes keeps the moment it was
// written, so tapping it plays what was being said, and AirPods' Next and Previous go from
// one line to the other.

/// One line of notes, and where in the recording it belongs.
public struct YapTimestampedNoteLine: Identifiable, Codable, Equatable, Sendable, YapRedactedDescription {
    public let id: UUID
    public var text: String
    /// Seconds into the recording, at the start of what was being said.
    public var snappedOffsetSeconds: Double
    public var createdAt: Date

    public init(id: UUID = UUID(), text: String, snappedOffsetSeconds: Double, createdAt: Date) {
        self.id = id
        self.text = text
        self.snappedOffsetSeconds = YapTimestampedNoteEngine.clamped(snappedOffsetSeconds)
        self.createdAt = createdAt
    }

    /// Reads offsets the way `init` does, so a damaged one cannot seek to nowhere.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(UUID.self, forKey: .id),
            text: try c.decode(String.self, forKey: .text),
            snappedOffsetSeconds: try c.decode(Double.self, forKey: .snappedOffsetSeconds),
            createdAt: try c.decode(Date.self, forKey: .createdAt)
        )
    }

    private enum CodingKeys: String, CodingKey { case id, text, snappedOffsetSeconds, createdAt }

    var redactedSummary: String { "offset: \(snappedOffsetSeconds)" }
}

public struct YapTimestampedNoteEngine: Codable, Equatable, Sendable {
    /// Previous goes to the start of the current mark when it is further in than this.
    public static let restartThreshold: TimeInterval = 3
    /// Something said longer ago than this is not what the note is about.
    public static let maxSnapDistance: TimeInterval = 30
    /// A player asked for 10 s can report 9.98 s. That is at the mark, not before it.
    static let seekTolerance: TimeInterval = 0.25

    /// In the order they stand in the notes, which need not be the order of time.
    public private(set) var lines: [YapTimestampedNoteLine]

    public init(lines: [YapTimestampedNoteLine] = []) {
        self.lines = lines
    }

    /// The notes as plain text, for wherever they are kept without times.
    public var plainText: String { lines.map(\.text).joined(separator: "\n") }

    // MARK: - Stamping

    /// The start of the utterance being said at `offset`, or `offset` itself when nobody has
    /// spoken for a while.
    public static func snappedOffset(for offset: TimeInterval, utteranceStarts: [TimeInterval]) -> TimeInterval {
        let offset = clamped(offset)
        guard let start = utteranceStarts.filter({ $0 >= 0 && $0 <= offset }).max(),
              offset - start <= maxSnapDistance else { return offset }
        return start
    }

    /// Adds a line at the end. `nil` for a blank one, which marks nothing.
    @discardableResult
    public mutating func addLine(
        _ text: String, at offset: TimeInterval, utteranceStarts: [TimeInterval], now: Date = Date()
    ) -> YapTimestampedNoteLine? {
        guard !Self.isBlank(text) else { return nil }
        let line = YapTimestampedNoteLine(
            text: text,
            snappedOffsetSeconds: Self.snappedOffset(for: offset, utteranceStarts: utteranceStarts),
            createdAt: now
        )
        lines.append(line)
        return line
    }

    /// Takes in the editor's whole text, after any edit. A line that was there keeps its
    /// moment, also while it is being reworded; a new one gets this moment. Blank lines are
    /// not kept: one is stamped when its first word is typed.
    public mutating func update(
        fromEditorText text: String, at offset: TimeInterval, utteranceStarts: [TimeInterval], now: Date = Date()
    ) {
        let incoming = text.components(separatedBy: .newlines).filter { !Self.isBlank($0) }
        var head = 0
        while head < min(incoming.count, lines.count), incoming[head] == lines[head].text { head += 1 }
        var tail = 0
        while tail < min(incoming.count, lines.count) - head,
              incoming[incoming.count - 1 - tail] == lines[lines.count - 1 - tail].text { tail += 1 }

        let replaced = Array(lines[head..<(lines.count - tail)])
        let edited = incoming[head..<(incoming.count - tail)]
        let snapped = Self.snappedOffset(for: offset, utteranceStarts: utteranceStarts)
        let middle = edited.enumerated().map { index, text -> YapTimestampedNoteLine in
            guard index < replaced.count else {
                return YapTimestampedNoteLine(text: text, snappedOffsetSeconds: snapped, createdAt: now)
            }
            var line = replaced[index]
            line.text = text
            return line
        }
        lines.replaceSubrange(head..<(lines.count - tail), with: middle)
    }

    @discardableResult
    public mutating func removeLine(id: UUID) -> Bool {
        guard let index = lines.firstIndex(where: { $0.id == id }) else { return false }
        lines.remove(at: index)
        return true
    }

    // MARK: - Playing

    /// Where to play from when a line is tapped. `nil` for a line that is no longer there.
    public func seekOffset(forLine id: UUID) -> TimeInterval? {
        lines.first { $0.id == id }?.snappedOffsetSeconds
    }

    /// Every moment with a note, in order. Two lines about one utterance are one mark.
    public var marks: [TimeInterval] { Self.marks(in: lines) }

    public static func marks(in lines: [YapTimestampedNoteLine]) -> [TimeInterval] {
        Set(lines.map(\.snappedOffsetSeconds)).sorted()
    }

    /// AirPods' Next. `nil` after the last mark.
    public static func nextMark(after position: TimeInterval, in lines: [YapTimestampedNoteLine]) -> TimeInterval? {
        let position = clamped(position)
        return marks(in: lines).first { $0 > position + seekTolerance }
    }

    /// AirPods' Previous, as a music player does it: more than 3 s into a mark it goes back
    /// to that mark's start, and otherwise to the one before. The first mark starts over.
    /// `nil` before the first mark.
    public static func previousMark(before position: TimeInterval, in lines: [YapTimestampedNoteLine]) -> TimeInterval? {
        let position = clamped(position)
        let passed = marks(in: lines).filter { $0 <= position + seekTolerance }
        guard let current = passed.last else { return nil }
        if position - current > restartThreshold { return current }
        return passed.dropLast().last ?? current
    }

    static func clamped(_ offset: TimeInterval) -> TimeInterval {
        offset.isFinite ? max(0, offset) : 0
    }

    private static func isBlank(_ text: String) -> Bool {
        text.allSatisfy(\.isWhitespace)
    }
}
