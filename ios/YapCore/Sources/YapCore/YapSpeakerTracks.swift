import Foundation

/// A conversation as one track for each person in it, under one playhead.
///
/// "You" come first, then the others in the order they first spoke. With more people than there is
/// room for, the ones who said least share the last track.
public struct YapSpeakerTracks: Equatable, Sendable {
    public struct Span: Equatable, Sendable {
        public var start: Double
        public var end: Double

        public init(start: Double, end: Double) {
            self.start = start
            self.end = end
        }
    }

    public struct Lane: Equatable, Identifiable, Sendable {
        /// The speaker's normalized name, or `others`.
        public var id: String
        public var name: String
        /// How many people share it. One, but for the last track.
        public var speakerCount: Int
        public var spans: [Span]

        public var isShared: Bool { id == YapSpeakerTracks.othersID }

        public func isSpeaking(at seconds: Double) -> Bool {
            // The last one to have begun, by halving: this is asked many times a second.
            var low = 0, high = spans.count
            while low < high {
                let middle = (low + high) / 2
                if spans[middle].start <= seconds { low = middle + 1 } else { high = middle }
            }
            return low > 0 && seconds < spans[low - 1].end
        }
    }

    public struct Turn: Equatable, Sendable {
        public var speaker: String
        public var start: Double
        public var end: Double

        public init(speaker: String, start: Double, end: Double) {
            self.speaker = speaker
            self.start = start
            self.end = end
        }
    }

    public static let othersID = "\u{1F}others"
    public static let maxLanes = 4
    /// Two turns of one person this close together are drawn as one.
    static let joins = 0.6

    public var duration: Double
    public var lanes: [Lane]

    public init(turns: [Turn], duration: Double, maxLanes: Int = Self.maxLanes) {
        let duration = duration.isFinite ? max(0, duration) : 0
        self.duration = duration
        struct Speaker {
            var name: String
            var order: Int
            var spans: [Span] = []
            var seconds = 0.0
        }
        var speakers: [String: Speaker] = [:]
        for turn in turns where turn.start.isFinite && turn.end.isFinite {
            let start = min(max(turn.start, 0), duration), end = min(max(turn.end, start), duration)
            guard end > start else { continue }
            let key = YapSpeakerPalette.normalized(turn.speaker)
            var speaker = speakers[key] ?? Speaker(name: turn.speaker, order: speakers.count)
            speaker.spans.append(Span(start: start, end: end))
            speaker.seconds += end - start
            speakers[key] = speaker
        }
        func precedes(_ a: (key: String, value: Speaker), _ b: (key: String, value: Speaker)) -> Bool {
            let (first, second) = (YapSpeakerPalette.isYou(a.key), YapSpeakerPalette.isYou(b.key))
            return first == second ? a.value.order < b.value.order : first
        }
        let everyone = speakers.sorted(by: precedes)
        let room = max(1, maxLanes)
        var shown = everyone, rest: [(key: String, value: Speaker)] = []
        if everyone.count > room {
            let keep = Set(everyone.sorted {
                let (first, second) = (YapSpeakerPalette.isYou($0.key), YapSpeakerPalette.isYou($1.key))
                if first != second { return first }
                return $0.value.seconds == $1.value.seconds ? $0.value.order < $1.value.order : $0.value.seconds > $1.value.seconds
            }.prefix(room - 1).map(\.key))
            shown = everyone.filter { keep.contains($0.key) }
            rest = everyone.filter { !keep.contains($0.key) }
        }
        lanes = shown.map { Lane(id: $0.key, name: $0.value.name, speakerCount: 1, spans: Self.joined($0.value.spans)) }
        if !rest.isEmpty {
            lanes.append(Lane(
                id: Self.othersID, name: shown.isEmpty ? "Everyone" : "\(rest.count) others", speakerCount: rest.count,
                spans: Self.joined(rest.flatMap(\.value.spans))))
        }
    }

    private static func joined(_ spans: [Span]) -> [Span] {
        var joined: [Span] = []
        for span in spans.sorted(by: { $0.start < $1.start }) {
            if let last = joined.last, span.start - last.end < joins {
                joined[joined.count - 1].end = max(last.end, span.end)
            } else {
                joined.append(span)
            }
        }
        return joined
    }

    /// Where `seconds` is along the tracks, 0 to 1.
    public func fraction(at seconds: Double) -> Double {
        duration > 0 && seconds.isFinite ? min(max(seconds / duration, 0), 1) : 0
    }

    /// What is under a finger `x` points along tracks that are `width` wide.
    public func seconds(at x: Double, width: Double) -> Double {
        width > 0 && x.isFinite ? min(max(x / width, 0), 1) * duration : 0
    }
}

/// The speeds a meeting can be listened to at.
public enum YapPlaybackRate {
    public static let all: [Double] = [1, 1.25, 1.5, 2]

    /// "1×", "1.25×".
    public static func label(_ rate: Double) -> String {
        rate.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }

    /// `rate` when it is one of them, and otherwise the normal one.
    public static func valid(_ rate: Double) -> Double {
        all.first { abs($0 - rate) < 0.01 } ?? 1
    }
}
