import Foundation

// Quote the Room: mark something said in a meeting, and for a minute Yap Keyboard offers to
// type it. Once. After that, or as soon as Privacy Lock is on, it is gone from the disk.

/// The marked utterance.
public struct YapQuoteChip: Codable, Equatable, Sendable, YapRedactedDescription {
    public static let maxTTLSeconds: TimeInterval = 60

    public var text: String
    public var speaker: String?
    public var markedAt: Date
    public var ttlSeconds: TimeInterval

    public init(text: String, speaker: String?, markedAt: Date, ttlSeconds: TimeInterval = Self.maxTTLSeconds) {
        self.text = text
        self.speaker = speaker
        self.markedAt = markedAt
        self.ttlSeconds = ttlSeconds
    }

    /// No older than its time to live, which is never more than 60 seconds whatever the file
    /// says. One marked in the future (the clock was set back) is not fresh either.
    public func isFresh(at now: Date) -> Bool {
        let age = now.timeIntervalSince(markedAt)
        return age >= -1 && age <= min(ttlSeconds, Self.maxTTLSeconds)
    }

    var redactedSummary: String { "ttl: \(ttlSeconds)" }
}

public final class YapQuoteTheRoomBuffer: @unchecked Sendable {
    static let fileName = "yap.compound.quoteTheRoom.v1.json"

    private let file: YapCompoundFile

    /// - Parameter directory: the App Group container, `YapSharedStore.containerURL`.
    public init(directory: URL) {
        file = YapCompoundFile(directory: directory, name: Self.fileName)
    }

    /// Keeps `text` as the one quote on offer, in place of any before it. With Privacy Lock
    /// on, or nothing to quote, the buffer is left empty.
    @discardableResult
    public func mark(text: String, speaker: String?, isPrivacyLocked: Bool, now: Date = Date()) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isPrivacyLocked, !text.isEmpty,
              let data = try? JSONEncoder().encode(YapQuoteChip(text: text, speaker: speaker, markedAt: now)) else {
            clear()
            return false
        }
        let isWritten = file.withLock { file.write(data) } ?? false
        // An older quote must not stand in for the one that could not be saved.
        if !isWritten { clear() }
        return isWritten
    }

    /// Whether there is a quote to show a chip for. One that has expired, or that Privacy
    /// Lock now covers, is deleted here.
    public func hasChip(now: Date = Date(), isPrivacyLocked: Bool) -> Bool {
        guard !isPrivacyLocked else {
            clear()
            return false
        }
        return file.withLock {
            switch file.read() {
            case .missing, .unreadable:
                return false
            case .data(let data):
                if Self.freshChip(in: data, at: now) != nil { return true }
                file.remove()
                return false
            }
        } ?? false
    }

    /// The quote, once. It is deleted before it is handed over, so of two processes asking
    /// at the same moment one gets it; and if it cannot be deleted, neither does.
    public func consumeChip(now: Date = Date(), isPrivacyLocked: Bool) -> YapQuoteChip? {
        guard !isPrivacyLocked else {
            clear()
            return nil
        }
        return file.withLock { () -> YapQuoteChip? in
            guard case .data(let data) = file.read(), file.remove() else { return nil }
            return Self.freshChip(in: data, at: now)
        } ?? nil
    }

    /// Call when Privacy Lock is switched on, and when a chip's minute is up. Never waits
    /// for the lock to be free: deleting is safe at any moment.
    @discardableResult
    public func clear() -> Bool {
        file.remove()
    }

    private static func freshChip(in data: Data, at now: Date) -> YapQuoteChip? {
        guard let chip = try? JSONDecoder().decode(YapQuoteChip.self, from: data), chip.isFresh(at: now) else {
            return nil
        }
        return chip
    }
}
