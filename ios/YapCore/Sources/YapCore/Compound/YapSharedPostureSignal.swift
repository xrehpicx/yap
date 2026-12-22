import Foundation

// Posture as a shared signal: whoever notices that the iPhone is being carried along says
// so once, and the keyboard's haptics and the dictation's patience both follow.

public enum YapSharedPosture: String, Codable, CaseIterable, Sendable {
    case held
    case walking
    case flat

    /// A tap is harder to feel mid-stride.
    public var hapticBoostMultiplier: Double { self == .walking ? 1.15 : 1.0 }
    /// How much longer a pause may last before it ends the dictation: people walking stop
    /// for breath and for kerbs.
    public var dictationEndpointingMultiplier: Double { self == .walking ? 1.35 : 1.0 }
}

public struct YapSharedPostureSignal: Codable, Equatable, Sendable {
    public static let maxTTLSeconds: TimeInterval = 15

    public var posture: YapSharedPosture
    public var updatedAt: Date
    public var ttlSeconds: TimeInterval

    public init(posture: YapSharedPosture, updatedAt: Date, ttlSeconds: TimeInterval = Self.maxTTLSeconds) {
        self.posture = posture
        self.updatedAt = updatedAt
        self.ttlSeconds = ttlSeconds
    }

    public func isFresh(at now: Date) -> Bool {
        let age = now.timeIntervalSince(updatedAt)
        return age >= -1 && age <= min(ttlSeconds, Self.maxTTLSeconds)
    }

    /// The posture while it is fresh, and `.held` after that.
    public func effectivePosture(at now: Date) -> YapSharedPosture {
        isFresh(at: now) ? posture : .held
    }

    public func hapticBoostMultiplier(at now: Date) -> Double {
        effectivePosture(at: now).hapticBoostMultiplier
    }

    public func dictationEndpointingMultiplier(at now: Date) -> Double {
        effectivePosture(at: now).dictationEndpointingMultiplier
    }
}

/// Where the signal is kept between Yap and Yap Keyboard. Only the latest posture, never
/// where it has been.
public final class YapSharedPostureStore: @unchecked Sendable {
    static let fileName = "yap.compound.posture.v1.json"
    /// The same posture is written again only after this long, to keep it from expiring.
    static let refreshInterval: TimeInterval = 5

    /// The signal, or when it was cleared. Clearing leaves its time behind, so that a publish
    /// that began before it and is saved after it does not bring the posture back.
    private struct Saved: Codable {
        var signal: YapSharedPostureSignal?
        var clearedAt: Date?
        /// When this was saved, by a clock nobody can set.
        var uptime = ProcessInfo.processInfo.systemUptime

        /// The moment a publish has to come after. `nil` once this was saved longer ago than
        /// a posture lasts: there is nothing left to protect, and after the clock has been
        /// set back it would otherwise keep every new posture out.
        var standsUntil: Date? {
            let age = ProcessInfo.processInfo.systemUptime - uptime
            guard age >= 0, age <= YapSharedPostureSignal.maxTTLSeconds else { return nil }
            return signal?.updatedAt ?? clearedAt
        }

        /// At the very moment of a clear, the clear stands.
        func gives(wayTo date: Date) -> Bool {
            guard let standsUntil else { return true }
            return signal == nil ? date > standsUntil : date >= standsUntil
        }
    }

    private let file: YapCompoundFile

    /// - Parameter directory: the App Group container, `YapSharedStore.containerURL`.
    public init(directory: URL) {
        file = YapCompoundFile(directory: directory, name: Self.fileName, maxBytes: 4_096)
    }

    /// Safe to call with every motion update: most of them write nothing.
    ///
    /// `false` when the posture was not taken: something newer is saved, it was cleared
    /// since `now`, or the file could not be used. There is no need to try again; the next
    /// motion update will.
    @discardableResult
    public func publish(_ posture: YapSharedPosture, now: Date = Date()) -> Bool {
        file.withLock { () -> Bool in
            let saved: Saved
            switch file.read() {
            case .unreadable: return false
            case .missing, .oversized: saved = Saved()
            case .data(let data): saved = Self.decode(data) ?? Saved()
            }
            guard saved.gives(wayTo: now) else { return false }
            if let signal = saved.signal, signal.posture == posture, signal.isFresh(at: now),
               now.timeIntervalSince(signal.updatedAt) < Self.refreshInterval {
                return true
            }
            return save(Saved(signal: YapSharedPostureSignal(posture: posture, updatedAt: now)))
        } ?? false
    }

    /// `.held` when nothing was published, it is too old, or it cannot be read. Read it once
    /// when a touch or a dictation begins, not on every key.
    public func currentPosture(now: Date = Date()) -> YapSharedPosture {
        guard case .data(let data) = file.read() else { return .held }
        return Self.decode(data)?.signal?.effectivePosture(at: now) ?? .held
    }

    /// Back to `.held`, whatever is saved, and for every publish that began before this.
    @discardableResult
    public func clear(now: Date = Date()) -> Bool {
        file.withLock { () -> Bool in
            var clearedAt = now
            // Never earlier than what it clears, or a publish from in between would count.
            if case .data(let data) = file.read(), let latest = Self.decode(data)?.standsUntil {
                clearedAt = max(now, latest)
            }
            return save(Saved(clearedAt: clearedAt))
        } ?? false
    }

    private func save(_ saved: Saved) -> Bool {
        guard let data = try? JSONEncoder().encode(saved) else { return false }
        return file.write(data)
    }

    private static func decode(_ data: Data) -> Saved? {
        try? JSONDecoder().decode(Saved.self, from: data)
    }
}
