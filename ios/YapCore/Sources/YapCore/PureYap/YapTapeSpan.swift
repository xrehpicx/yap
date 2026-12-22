import Foundation

// What the four Living Tape features share: a checked stretch of a recording, where the
// locks stand, and when each word of a turn was said.

public enum YapTapeTime {
    /// The longest recording an offset may point into. Anything past it is a broken number.
    public static let maxTimelineSeconds: Double = 24 * 60 * 60

    /// Finite, not negative, and inside the longest recording there is.
    public static func isValid(_ seconds: Double) -> Bool {
        seconds.isFinite && seconds >= 0 && seconds <= maxTimelineSeconds
    }
}

/// Whether what was said may be read, shown or saved right now.
///
/// Fails closed: a lock whose state is not known (`nil`) counts as locked. An iPhone without
/// a vault says so with `vaultLocked: false`.
public struct YapTapeLocks: Equatable, Sendable {
    public var privacyLocked: Bool?
    public var vaultLocked: Bool?

    public init(privacyLocked: Bool?, vaultLocked: Bool?) {
        self.privacyLocked = privacyLocked
        self.vaultLocked = vaultLocked
    }

    public var isOpen: Bool {
        privacyLocked == false && vaultLocked == false
    }
}

/// A stretch of one recording. Cannot hold NaN, infinite, negative, inverted, empty or
/// oversized times, also not when it is read back from disk.
public struct YapTapeSpan: Codable, Equatable, Hashable, Sendable {
    public let startSeconds: Double
    public let endSeconds: Double

    public init?(startSeconds: Double, endSeconds: Double, maxLength: Double = YapTapeTime.maxTimelineSeconds) {
        guard YapTapeTime.isValid(startSeconds), YapTapeTime.isValid(endSeconds),
              endSeconds > startSeconds, endSeconds - startSeconds <= maxLength else { return nil }
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let span = YapTapeSpan(
            startSeconds: try c.decode(Double.self, forKey: .startSeconds),
            endSeconds: try c.decode(Double.self, forKey: .endSeconds)
        ) else {
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath, debugDescription: "Not a tape span"))
        }
        self = span
    }

    private enum CodingKeys: String, CodingKey {
        case startSeconds, endSeconds
    }

    public var durationSeconds: Double {
        endSeconds - startSeconds
    }

    /// The part of the span the audio really has. `nil` when it has none of it.
    public func clamped(toDuration duration: Double) -> YapTapeSpan? {
        guard YapTapeTime.isValid(duration) else { return nil }
        return YapTapeSpan(startSeconds: startSeconds, endSeconds: min(endSeconds, duration))
    }

    /// How many seconds two spans of the same recording share.
    func sharedSeconds(with other: YapTapeSpan) -> Double {
        max(0, min(endSeconds, other.endSeconds) - max(startSeconds, other.startSeconds))
    }
}

/// One word and when it was said, in seconds into the recording.
public struct YapTapeWord: Equatable, Sendable {
    public var text: String
    public var startSeconds: Double
    public var endSeconds: Double

    public init(text: String, startSeconds: Double, endSeconds: Double) {
        self.text = text
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

enum YapTapeWords {
    /// The words of `text` with their times. `timings` are used when they are sound and there
    /// is one for every word; otherwise the words are spread evenly over the turn.
    static func timed(text: String, span: YapTapeSpan, timings: [YapTapeWord]) -> [YapTapeWord] {
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return [] }
        if timings.count == tokens.count, areSound(timings, in: span) {
            return zip(tokens, timings).map {
                YapTapeWord(text: $0, startSeconds: $1.startSeconds, endSeconds: $1.endSeconds)
            }
        }
        let step = span.durationSeconds / Double(tokens.count)
        return tokens.enumerated().map { index, token in
            YapTapeWord(
                text: token,
                startSeconds: span.startSeconds + Double(index) * step,
                endSeconds: min(span.endSeconds, span.startSeconds + Double(index + 1) * step)
            )
        }
    }

    private static func areSound(_ timings: [YapTapeWord], in span: YapTapeSpan) -> Bool {
        var last = span.startSeconds
        for word in timings {
            guard YapTapeTime.isValid(word.startSeconds), YapTapeTime.isValid(word.endSeconds),
                  word.startSeconds >= last, word.endSeconds >= word.startSeconds,
                  word.endSeconds <= span.endSeconds else { return false }
            last = word.startSeconds
        }
        return true
    }
}
