import Foundation

// What an Apple Watch and Yap on the iPhone say to each other. The Watch asks, the iPhone
// decides: it alone knows whether a command is new, still wanted, and what may be shown.

/// A tap on the Watch.
public enum YapWatchRemoteCommand: Codable, Equatable, Sendable {
    case markMoment(commandID: UUID, tappedAt: Date, snapToThoughtStart: Bool)
    case snoozeAmbient(commandID: UUID, durationSeconds: TimeInterval)
    case resumeAmbient(commandID: UUID)
    case requestSnapshot(commandID: UUID)

    /// The same each time the Watch sends the command again.
    public var commandID: UUID {
        switch self {
        case .markMoment(let id, _, _), .snoozeAmbient(let id, _), .resumeAmbient(let id), .requestSnapshot(let id):
            return id
        }
    }
}

/// A command and when it was given. Only a mark has a time of its own, and a snooze that was
/// stuck on its way for ten minutes is not wanted any more either.
public struct YapWatchRemoteEnvelope: Codable, Equatable, Sendable {
    public let command: YapWatchRemoteCommand
    /// By the Watch's clock, when the button was tapped. Not changed when it is sent again.
    public let issuedAt: Date

    public init(command: YapWatchRemoteCommand, issuedAt: Date) {
        self.command = command
        self.issuedAt = issuedAt
    }
}

public enum YapWatchLiveMode: String, Codable, CaseIterable, Sendable {
    case idle
    case ambient
    case meeting
    case snoozed
}

/// What the Watch shows. Nothing in it can be changed after it is made, so the label under
/// Privacy Lock is the generic one however it came about, decoded included.
public struct YapWatchSessionSnapshot: Codable, Equatable, Sendable {
    public let mode: YapWatchLiveMode
    public let startedAt: Date?
    public let snoozeEndsAt: Date?
    public let markCount: Int
    public let displayLabel: String
    public let isPrivacyLocked: Bool

    /// - Parameter displayLabel: the meeting's title, say. Not looked at under Privacy Lock.
    public init(
        mode: YapWatchLiveMode,
        startedAt: Date? = nil,
        snoozeEndsAt: Date? = nil,
        markCount: Int = 0,
        displayLabel: String? = nil,
        isPrivacyLocked: Bool
    ) {
        self.mode = mode
        self.startedAt = mode == .idle ? nil : startedAt
        self.snoozeEndsAt = mode == .snoozed ? snoozeEndsAt : nil
        self.markCount = max(0, markCount)
        self.isPrivacyLocked = isPrivacyLocked
        let generic = mode == .meeting ? "Recording" : "Ambient"
        let given = displayLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.displayLabel = isPrivacyLocked || given.isEmpty ? generic : given
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            mode: c.decode(YapWatchLiveMode.self, forKey: .mode),
            startedAt: c.decodeIfPresent(Date.self, forKey: .startedAt),
            snoozeEndsAt: c.decodeIfPresent(Date.self, forKey: .snoozeEndsAt),
            markCount: c.decode(Int.self, forKey: .markCount),
            displayLabel: c.decodeIfPresent(String.self, forKey: .displayLabel),
            isPrivacyLocked: c.decode(Bool.self, forKey: .isPrivacyLocked)
        )
    }
}

extension YapWatchSessionSnapshot: YapPrivateDescription {}

/// What the iPhone does for a command.
public enum YapWatchRemoteAction: Equatable, Sendable {
    /// - Parameters:
    ///   - markedAt: where the mark goes: the start of the thought when that was asked for and
    ///     is known, otherwise the tap.
    ///   - tappedAt: never later than now, whatever the Watch's clock says.
    case markMoment(markedAt: Date, tappedAt: Date, snappedToThoughtStart: Bool)
    case snoozeAmbient(until: Date)
    case resumeAmbient
    case sendSnapshot
}

public enum YapWatchRemoteOutcome: Equatable, Sendable {
    case perform(YapWatchRemoteAction)
    /// Done already. The Watch did not hear back, so it is answered again, and that is all.
    case duplicate
    /// Given too long ago, or by a clock that is too far ahead to tell.
    case stale
}

/// Decides about each command once. Codable, so that Yap can keep it: opened anew by a command
/// the Watch sends for the second time, it still knows the first.
public struct YapWatchRemoteRouter: Codable, Equatable, Sendable {
    public static let staleAfter: TimeInterval = 60
    /// How far ahead the Watch's clock may be.
    public static let clockSkewAllowance: TimeInterval = 60
    public static let defaultSnooze: TimeInterval = 15 * 60
    public static let minimumSnooze: TimeInterval = 60
    public static let maximumSnooze: TimeInterval = 4 * 60 * 60
    /// The longest a thought may have been going on for a mark to go back to its start.
    public static let thoughtLookback: TimeInterval = 90
    public static let rememberedCommands = 128

    /// Oldest first.
    private var recentIDs: [UUID] = []

    public init() {}

    public init(from decoder: Decoder) throws {
        let ids = try decoder.container(keyedBy: CodingKeys.self).decode([UUID].self, forKey: .recentIDs)
        recentIDs = Array(ids.suffix(Self.rememberedCommands))
    }

    /// - Parameter thoughtStarts: when each recent stretch of speech began, for a mark.
    public mutating func route(
        _ envelope: YapWatchRemoteEnvelope, now: Date, thoughtStarts: [Date] = []
    ) -> YapWatchRemoteOutcome {
        let command = envelope.command
        // Asked first: one that was carried out and is sent again late was not too late.
        guard !recentIDs.contains(command.commandID) else { return .duplicate }

        // Each on its own: a good tap does not vouch for an envelope from the future, nor a good
        // envelope for the tap in it.
        guard Self.isCurrent(envelope.issuedAt, now: now) else { return .stale }
        if case .markMoment(_, let tappedAt, _) = command, !Self.isCurrent(tappedAt, now: now) { return .stale }

        recentIDs.append(command.commandID)
        if recentIDs.count > Self.rememberedCommands {
            recentIDs.removeFirst(recentIDs.count - Self.rememberedCommands)
        }

        switch command {
        case .markMoment(_, let tappedAt, let snapToThoughtStart):
            let tap = min(tappedAt, now)
            let start = snapToThoughtStart ? Self.thoughtStart(before: tap, in: thoughtStarts) : nil
            return .perform(.markMoment(markedAt: start ?? tap, tappedAt: tap, snappedToThoughtStart: start != nil))
        case .snoozeAmbient(_, let seconds):
            return .perform(.snoozeAmbient(until: now.addingTimeInterval(Self.clampedSnooze(seconds))))
        case .resumeAmbient:
            return .perform(.resumeAmbient)
        case .requestSnapshot:
            return .perform(.sendSnapshot)
        }
    }

    /// Fifteen minutes for what is no length of time, and otherwise one minute to four hours.
    public static func clampedSnooze(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite, seconds > 0 else { return defaultSnooze }
        return min(max(seconds, minimumSnooze), maximumSnooze)
    }

    private static func isCurrent(_ date: Date, now: Date) -> Bool {
        (-clockSkewAllowance...staleAfter).contains(now.timeIntervalSince(date))
    }

    private static func thoughtStart(before tap: Date, in starts: [Date]) -> Date? {
        starts.filter { (0...thoughtLookback).contains(tap.timeIntervalSince($0)) }.max()
    }
}
