import Foundation

/// The audio of what has just been written down, while a window can still cut into it: a sentence
/// that goes on past the cutoff is read again up to there.
///
/// In memory only, and gone by itself once no window reaches it, whether or not anybody goes on
/// talking. None is kept while Privacy Lock is on. What is left then is when each turn was said, so
/// that one a window cuts into still goes: all of it, since it cannot be read again.
public struct YapGhostRecentReads<Audio> {
    private struct Read {
        let turn: UUID
        let startedAt: Date
        let duration: TimeInterval
        var audio: Audio?
        /// By the clock as it is now.
        var expiresAt: Date
    }

    /// From when a sentence began.
    public static var lifetime: TimeInterval { YapGhostQuarantine.settleTime }

    private var reads: [Read] = []

    public init() {}

    public var isEmpty: Bool { reads.isEmpty }
    public var holdsAudio: Bool { reads.contains { $0.audio != nil } }

    public mutating func add(
        _ audio: Audio, as turn: UUID, startedAt: Date, duration: TimeInterval, isLocked: Bool, at now: Date
    ) {
        expire(at: now)
        if isLocked { lock() }
        let expiresAt = min(startedAt, now).addingTimeInterval(Self.lifetime)
        guard expiresAt > now else { return }
        reads.append(Read(
            turn: turn, startedAt: startedAt, duration: duration, audio: isLocked ? nil : audio, expiresAt: expiresAt))
    }

    /// Called whenever `nextExpiry` has come.
    public mutating func expire(at now: Date) {
        reads.removeAll { $0.expiresAt <= now }
        // A clock that was set back makes nothing last longer.
        let latest = now.addingTimeInterval(Self.lifetime)
        for index in reads.indices { reads[index].expiresAt = min(reads[index].expiresAt, latest) }
    }

    public var nextExpiry: Date? { reads.map(\.expiresAt).min() }

    /// Privacy Lock is on: every sample goes, now.
    public mutating func lock() {
        for index in reads.indices { reads[index].audio = nil }
    }

    public mutating func clear() { reads = [] }

    /// A window has opened, and all of this is done with.
    ///
    /// - Returns: the turns that go on past `cutoff`, which are to be deleted, and the audio of the
    ///   ones that began before it, to be read again up to there.
    public mutating func take(from cutoff: Date) -> (turns: [UUID], again: [Audio]) {
        defer { reads = [] }
        let gone = reads.filter { $0.startedAt.addingTimeInterval($0.duration) > cutoff }
        return (gone.map(\.turn), gone.filter { $0.startedAt < cutoff }.compactMap(\.audio))
    }
}
