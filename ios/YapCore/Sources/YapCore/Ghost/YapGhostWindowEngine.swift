import Foundation

/// When this device stops recording because somebody nearby is in Ghost Mode, from when on what
/// it recorded goes, and when it carries on.
///
///   clear → holding → ghosted → tail → clear
///
///   Hold      A Ghost beacon is close enough. What is heard from here on is only in memory, until
///             its frame has been read. That may take `holdLimit`.
///   Release   It was one of the user's own devices. Nothing is lost.
///   Open      It was not, or it could not be read in time. What was recorded from `cutoff` on
///             goes, and nothing more is recorded.
///   Close     It said that it is ending, and `endingGrace` has passed, or it has not been seen
///             for `sightingGrace`.
///
/// Knows the time and nothing else: not who is talking, not what was said, not who anybody is.
/// So it does the same whether the speakers were told apart, mixed up or never looked at, and
/// there is nobody it could mistake for somebody else. The only thing it ever takes away is what
/// this device itself recorded since `cutoff`, which is never more than `reach` ago.
public struct YapGhostWindowEngine: Equatable, Sendable {
    public enum Phase: Equatable, Sendable { case clear, holding, ghosted, tail }

    /// What came of reading a beacon's frame.
    public enum Reading: Equatable, Sendable {
        case own
        case other(isActive: Bool)
        /// No frame, or none this version can read.
        case unreadable
    }

    public enum Effect: Equatable, Sendable {
        case hold
        case release
        case open(cutoff: Date)
        case close
    }

    public static let holdLimit: TimeInterval = 2.5
    /// How far before the first sighting the window reaches: somebody was there before their
    /// beacon was heard.
    public static let preRoll: TimeInterval = 20
    /// The furthest back from now a window ever reaches, whatever happened in between. What is
    /// younger is not written to a file that cannot be taken back, and not sent to another device.
    public static let reach: TimeInterval = 30
    public static let endingGrace: TimeInterval = 5
    public static let sightingGrace: TimeInterval = 20
    /// Starting points, in dBm. To be measured with real devices.
    public static let enterRSSI = -72
    public static let exitRSSI = -82

    /// Unseen for this long, a beacon is fading.
    private static let fadeAfter: TimeInterval = 10
    /// An own device is remembered this long after it was last seen, so that it is not held for again.
    private static let memory: TimeInterval = 60
    /// One that has ended is remembered for as long as it goes on saying so
    /// (`YapGhostSession.endingServe`) and a little longer, however often it is seen. After that it
    /// is somebody new: they may have turned it on again. Less than `preRoll`, so that nothing
    /// said meanwhile is out of reach.
    static let endedMemory: TimeInterval = 15
    private static let sourceLimit = 64

    private enum Standing: Equatable, Sendable {
        case unread(since: Date)
        case own
        case ghost
        case ended(at: Date)
    }

    private struct Source: Equatable, Sendable {
        var standing: Standing
        var lastSeen: Date
    }

    public private(set) var phase = Phase.clear
    private var sources: [UUID: Source] = [:]
    private var isOpen = false

    public init() {}

    /// A beacon was seen. `source` is what the system calls it for now, and says nothing else.
    public mutating func sighted(_ source: UUID, rssi: Int, at now: Date) -> [Effect] {
        var effects = tick(at: now)
        // Bluetooth says 127 when it does not know.
        let isHeard = rssi < 20
        if sources[source] != nil {
            if isHeard, rssi >= Self.exitRSSI { sources[source]?.lastSeen = now }
        } else if isHeard, rssi >= Self.enterRSSI {
            let crowdedOut = makeRoom()
            let isFirst = !hasUnread
            sources[source] = Source(standing: .unread(since: now), lastSeen: now)
            if let crowdedOut { effects += settle(opener: crowdedOut, wasHolding: false, at: now) }
            if !isOpen, isFirst { effects.append(.hold) }
        }
        updatePhase(at: now)
        return effects
    }

    /// A beacon's frame was read, or could not be. One that was never seen counts as seen now: a
    /// sender may come to this device as well.
    public mutating func read(_ source: UUID, _ reading: Reading, at now: Date) -> [Effect] {
        var effects = tick(at: now)
        let before = sources[source]?.standing
        var since = now
        if case .unread(let first)? = before { since = first }
        var opener: Date?

        let crowdedOut = before == nil ? makeRoom() : nil
        func note(_ standing: Standing) { sources[source] = Source(standing: standing, lastSeen: now) }
        switch (reading, before) {
        case (.own, _):
            note(.own)
        case (.other(isActive: true), _):
            note(.ghost)
            opener = since
        case (.other(isActive: false), .ended(let at)?):
            note(.ended(at: at))
        case (.other(isActive: false), .ghost?):
            note(.ended(at: now))
        case (.other(isActive: false), _):
            note(.ended(at: now))
            opener = since
        case (.unreadable, nil), (.unreadable, .unread?), (.unreadable, .ended?):
            // One that has ended may have been turned on again.
            note(.ghost)
            opener = since
        case (.unreadable, .own?), (.unreadable, .ghost?):
            break // It is known already.
        }
        if let crowdedOut { opener = min(opener ?? crowdedOut, crowdedOut) }
        effects += settle(opener: opener, wasHolding: before.map(Self.isUnread) ?? false, at: now)
        return effects
    }

    /// Time has passed. Called whenever `nextDeadline` has come, and by the other two.
    public mutating func tick(at now: Date) -> [Effect] {
        var opener: Date?
        for (id, source) in sources {
            var source = source
            // A clock that was set back makes nothing last longer.
            source.lastSeen = min(source.lastSeen, now)
            switch source.standing {
            case .unread(let since):
                let since = min(since, now)
                source.standing = .unread(since: since)
                if now.timeIntervalSince(since) >= Self.holdLimit {
                    source.standing = .ghost
                    opener = min(opener ?? since, since)
                }
            case .ended(let at):
                source.standing = .ended(at: min(at, now))
            case .own, .ghost:
                break
            }
            sources[id] = source
        }
        return settle(opener: opener, wasHolding: false, at: now)
    }

    /// The recording is about to end, and what is being held with it: there is no time left to
    /// find out whose beacon it is, so it is not taken for the user's own.
    public mutating func settleHold(at now: Date) -> [Effect] {
        var effects = tick(at: now)
        var opener: Date?
        for (id, source) in sources {
            guard case .unread(let since) = source.standing else { continue }
            sources[id]?.standing = .ghost
            opener = min(opener ?? since, since)
        }
        effects += settle(opener: opener, wasHolding: false, at: now)
        return effects
    }

    /// Nobody is listening for beacons any more.
    public mutating func stop() -> [Effect] {
        defer { self = Self() }
        if isOpen { return [.close] }
        return hasUnread ? [.release] : []
    }

    /// When `tick` has something to do next.
    public var nextDeadline: Date? {
        sources.values.compactMap { source -> Date? in
            switch source.standing {
            case .unread(let since): return since.addingTimeInterval(Self.holdLimit)
            case .ghost: return source.lastSeen.addingTimeInterval(Self.sightingGrace)
            case .ended(let at): return isOpen ? at.addingTimeInterval(Self.endingGrace) : nil
            case .own: return nil
            }
        }.min()
    }

    public static func cutoff(firstSighting: Date, now: Date) -> Date {
        max(firstSighting.addingTimeInterval(-preRoll), now.addingTimeInterval(-reach))
    }

    // MARK: Inside

    private static func isUnread(_ standing: Standing) -> Bool {
        if case .unread = standing { return true }
        return false
    }

    private var hasUnread: Bool { sources.values.contains { Self.isUnread($0.standing) } }

    /// - Parameter opener: when a beacon that turns out to stop this device was first seen.
    private mutating func settle(opener: Date?, wasHolding: Bool, at now: Date) -> [Effect] {
        defer { updatePhase(at: now) }
        sources = sources.filter { _, source in
            let unseen = now.timeIntervalSince(source.lastSeen)
            switch source.standing {
            case .unread: return true
            case .ghost: return unseen < Self.sightingGrace
            case .own: return unseen < Self.memory
            case .ended(let at): return now.timeIntervalSince(at) < Self.endedMemory
            }
        }
        var effects: [Effect] = []
        if !isOpen {
            guard let opener else { return wasHolding && !hasUnread ? [.release] : [] }
            isOpen = true
            effects.append(.open(cutoff: Self.cutoff(firstSighting: opener, now: now)))
            // On to whether it is over already: the app may not have been run for a while, and then
            // there is nobody left whose going would close it.
        }
        let isStillThere = sources.values.contains { source in
            switch source.standing {
            case .unread, .ghost: return true
            case .ended(let at): return now.timeIntervalSince(at) < Self.endingGrace
            case .own: return false
            }
        }
        guard !isStillThere else { return effects }
        isOpen = false
        return effects + [.close]
    }

    private mutating func updatePhase(at now: Date) {
        guard isOpen else {
            phase = hasUnread ? .holding : .clear
            return
        }
        let isNear = sources.values.contains { source in
            switch source.standing {
            case .unread: return true
            case .ghost: return now.timeIntervalSince(source.lastSeen) < Self.fadeAfter
            case .own, .ended: return false
            }
        }
        phase = isNear ? .ghosted : .tail
    }

    /// Somebody could make up any number of beacons. The ones that hold nothing go first. When every
    /// one of them is still unread there is no telling whose they are in time, and forgetting one
    /// would only begin its wait again: they are all taken for strangers'.
    ///
    /// - Returns: when the first of those was seen, which is an opener for `settle`.
    private mutating func makeRoom() -> Date? {
        guard sources.count >= Self.sourceLimit else { return nil }
        var opener: Date?
        if sources.values.allSatisfy({ Self.isUnread($0.standing) }) {
            for (id, source) in sources {
                guard case .unread(let since) = source.standing else { continue }
                sources[id]?.standing = .ghost
                opener = min(opener ?? since, since)
            }
        }
        func rank(_ standing: Standing) -> Int {
            switch standing {
            case .ended: return 0
            case .own: return 1
            case .ghost: return 2
            case .unread: return 3
            }
        }
        let first = sources.min { (rank($0.value.standing), $0.value.lastSeen) < (rank($1.value.standing), $1.value.lastSeen) }
        if let first { sources[first.key] = nil }
        return opener
    }
}
