import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// Something that was heard and written down, on its way into a chat. Only what was kept: what Ghost Mode held
/// back never got as far as the timeline or the file of a meeting, and there is nothing here to ask for it.
public struct YapMeshSpoken: Equatable, Sendable, YapperSecret {
    public var speaker: String
    public var text: String
    public var time: Date
    public var isMe: Bool
    /// "Speaker 2": nobody has given this voice a name.
    public var isUnnamed: Bool

    public init(speaker: String, text: String, time: Date, isMe: Bool, isUnnamed: Bool) {
        self.speaker = speaker
        self.text = text
        self.time = time
        self.isMe = isMe
        self.isUnnamed = isUnnamed
    }
}

public enum YapMeshShare {
    public static let longestClip: TimeInterval = 120

    /// One unbroken part of the audio of a meeting: when it began, where it is in the file, and how long it is.
    public struct Stretch: Equatable, Sendable {
        public var start: Date
        public var offset: TimeInterval
        public var duration: TimeInterval

        public init(start: Date, offset: TimeInterval, duration: TimeInterval) {
            self.start = start
            self.offset = offset
            self.duration = duration
        }
    }

    /// The voices in the order in which they first speak, and which of them each line is.
    private static func voices(_ lines: [YapMeshSpoken]) -> (all: [YapMeshSpoken], of: [Int]) {
        var all: [YapMeshSpoken] = [], places: [String: Int] = [:]
        let of = lines.map { line -> Int in
            let key = line.isMe ? "\u{0}" : line.speaker.lowercased()
            if let place = places[key] { return place }
            places[key] = all.count
            all.append(line)
            return all.count - 1
        }
        return (all, of)
    }

    /// "Includes 3 voices: you, Maya, and 1 other." For whoever is about to send it.
    public static func notice(_ lines: [YapMeshSpoken]) -> String? {
        let all = voices(lines).all
        return YapMeshWords.voices(
            all.count, names: all.filter { !$0.isMe && !$0.isUnnamed }.map(\.speaker), includesMe: all.contains(where: \.isMe))
    }

    /// Puts what was said into `outgoing`. One's own name goes along. Those of others only when that was chosen.
    public static func fill(_ outgoing: inout YapMeshOutgoing, with lines: [YapMeshSpoken], myName: String, givesNames: Bool) {
        let (all, of) = voices(lines)
        outgoing.voices = all.count
        outgoing.names = all.map { $0.isMe ? myName : givesNames && !$0.isUnnamed ? $0.speaker : "" }
        outgoing.transcript = .init(lines: zip(lines, of).map { .init(voice: $1, text: $0.text) })
    }

    /// A moment of Ambient, in words: an iPhone keeps none of its sound.
    public static func moment(_ lines: [YapMeshSpoken], end: Date) -> YapMeshOutgoing? {
        guard let first = lines.first else { return nil }
        var outgoing = YapMeshOutgoing(kind: .moment, file: Data(), mime: "", source: .ambient, time: first.time)
        outgoing.duration = max(0, end.timeIntervalSince(first.time))
        return outgoing
    }

    public struct Clip: Equatable, Sendable {
        /// In the file.
        public let from: TimeInterval
        public let to: TimeInterval
        public let lines: [YapMeshSpoken]
        /// By the clock of the meeting.
        public let start: TimeInterval
        public let end: TimeInterval
        public var duration: TimeInterval { to - from }
    }

    /// The part of a meeting from one line to another, two minutes at most. Where nothing was recorded, because
    /// the meeting was paused or somebody nearby was in Ghost Mode, the file has nothing, and so has the clip.
    ///
    /// - Parameter stretches: none when the meeting has no audio. Then the clip is words alone.
    public static func clip(
        _ lines: [YapMeshSpoken], from first: Int, to last: Int, startedAt: Date, stretches: [Stretch]
    ) -> Clip? {
        guard lines.indices.contains(first), lines.indices.contains(last), first <= last else { return nil }
        let from = place(of: lines[first].time, in: stretches), total = stretches.map { $0.offset + $0.duration }.max() ?? 0
        // To where the next one begins to speak.
        let next = last + 1 < lines.count ? place(of: lines[last + 1].time, in: stretches) : total
        let to = min(max(next, from), from + longestClip, total)
        let begin = lines[first].time
        let kept = lines[first...last].filter {
            stretches.isEmpty ? $0.time.timeIntervalSince(begin) < longestClip : place(of: $0.time, in: stretches) < to || $0.time == begin
        }
        guard let end = kept.last else { return nil }
        let start = max(0, begin.timeIntervalSince(startedAt))
        return Clip(
            from: from, to: to, lines: kept, start: start,
            end: max(start, stretches.isEmpty ? end.time.timeIntervalSince(startedAt) : start + (to - from)))
    }

    private static func place(of date: Date, in stretches: [Stretch]) -> TimeInterval {
        for stretch in stretches.sorted(by: { $0.start < $1.start }) {
            if date < stretch.start { return stretch.offset }
            if date <= stretch.start.addingTimeInterval(stretch.duration) { return stretch.offset + date.timeIntervalSince(stretch.start) }
        }
        return stretches.map { $0.offset + $0.duration }.max() ?? 0
    }
}

/// Whether there is a Chats tab: once somebody has a Yapper ID. Saved in the app's own defaults, so that the
/// tabs do not move when Privacy Lock goes on and nobody can tell any more.
public struct YapMeshTab: @unchecked Sendable {
    static let key = "yap.chats.tab"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public var isShown: Bool { defaults.bool(forKey: Self.key) }
    /// Nobody has looked yet, as after an update.
    public var isUnknown: Bool { defaults.object(forKey: Self.key) == nil }

    /// - Parameter hasIdentity: nil when it cannot be told, under Privacy Lock. Then it stays as it is.
    public func learn(hasIdentity: Bool?) {
        guard let hasIdentity, isUnknown || isShown != hasIdentity else { return }
        defaults.set(hasIdentity, forKey: Self.key)
    }
}
