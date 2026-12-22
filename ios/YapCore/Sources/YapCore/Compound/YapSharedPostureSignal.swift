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

    private let file: YapCompoundFile

    /// - Parameter directory: the App Group container, `YapSharedStore.containerURL`.
    public init(directory: URL) {
        file = YapCompoundFile(directory: directory, name: Self.fileName)
    }

    /// Safe to call with every motion update: most of them write nothing.
    @discardableResult
    public func publish(_ posture: YapSharedPosture, now: Date = Date()) -> Bool {
        if let saved = load(), saved.posture == posture, saved.isFresh(at: now),
           now.timeIntervalSince(saved.updatedAt) < Self.refreshInterval {
            return true
        }
        guard let data = try? JSONEncoder().encode(YapSharedPostureSignal(posture: posture, updatedAt: now)) else {
            return false
        }
        return file.write(data)
    }

    /// `.held` when nothing was published, it is too old, or it cannot be read. Read it once
    /// when a touch or a dictation begins, not on every key.
    public func currentPosture(now: Date = Date()) -> YapSharedPosture {
        load()?.effectivePosture(at: now) ?? .held
    }

    @discardableResult
    public func clear() -> Bool {
        file.remove()
    }

    private func load() -> YapSharedPostureSignal? {
        guard case .data(let data) = file.read() else { return nil }
        return try? JSONDecoder().decode(YapSharedPostureSignal.self, from: data)
    }
}
