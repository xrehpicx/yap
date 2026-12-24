import Foundation

/// What was said in meetings that somebody else recorded and shared. Kept apart from the timeline of this iPhone:
/// that is what was heard here, and has room for so many turns. In the app's own container, protected, and in no
/// backup, like the audio of meetings.
public struct YapKeptMeetings: Sendable {
    public static let directoryName = "shared-meetings"
    public static let protection = FileProtectionType.completeUnlessOpen
    private let directory: URL
    private let isLocked: @Sendable () -> Bool

    /// - Parameter isLocked: Privacy Lock, read afresh. Nothing is read or written under it.
    public init(directory: URL, isLocked: @escaping @Sendable () -> Bool) {
        self.directory = directory
        self.isLocked = isLocked
    }

    private func url(_ meeting: UUID) -> URL { directory.appendingPathComponent("\(meeting.uuidString.lowercased()).json") }

    public func save(_ turns: [YapTranscriptTurn], for meeting: UUID) throws {
        guard !isLocked() else { throw CocoaError(.userCancelled) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: Self.protection, .posixPermissions: 0o700])
        var values = URLResourceValues(), folder = directory
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUnlessOpen)
        #endif
        try JSONEncoder().encode(turns.map { turn in
            var turn = turn
            turn.sessionId = meeting
            return turn
        }).write(to: url(meeting), options: options)
        // It came on while it was written.
        guard !isLocked() else {
            remove(meeting)
            throw CocoaError(.userCancelled)
        }
    }

    /// Of every meeting that is still there. The files of those that are not are removed.
    public func turns(of meetings: [YapMeetingSession]) -> [YapTranscriptTurn] {
        guard !isLocked() else { return [] }
        let turns = meetings.filter { $0.sharedBy != nil }.flatMap { meeting -> [YapTranscriptTurn] in
            guard let data = try? Data(contentsOf: url(meeting.id)) else { return [] }
            return (try? JSONDecoder().decode([YapTranscriptTurn].self, from: data)) ?? []
        }
        return isLocked() ? [] : turns
    }

    public func remove(_ meeting: UUID) { try? FileManager.default.removeItem(at: url(meeting)) }

    /// Only once the meetings could be read: with none of them, nothing says which files are still wanted.
    public func sweep(keeping meetings: [YapMeetingSession]) {
        let kept = Set(meetings.map { "\($0.id.uuidString.lowercased()).json" })
        guard !kept.isEmpty, !isLocked() else { return }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where !kept.contains(name) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}
