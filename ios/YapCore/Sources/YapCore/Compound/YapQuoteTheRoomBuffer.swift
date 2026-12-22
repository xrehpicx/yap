import Foundation

// Quote the Room: mark something said in a meeting, and for a minute Yap Keyboard offers to
// type it. Once. After that, or as soon as Privacy Lock is on, it is gone from the disk.

/// The marked utterance.
public struct YapQuoteChip: Codable, Equatable, Sendable, YapRedactedDescription {
    public static let maxTTLSeconds: TimeInterval = 60
    /// Limits in UTF-8 bytes, since one character can be any number of them. Several minutes
    /// of speech, and a long name.
    public static let maxTextBytes = 8_192
    public static let maxSpeakerBytes = 256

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

    var isWithinLimits: Bool {
        text.utf8.count <= Self.maxTextBytes && (speaker?.utf8.count ?? 0) <= Self.maxSpeakerBytes
    }

    var redactedSummary: String { "ttl: \(ttlSeconds)" }
}

public final class YapQuoteTheRoomBuffer: @unchecked Sendable {
    static let fileName = "yap.compound.quoteTheRoom.v1.json"

    /// Room for a quote at its limits with every byte of it escaped.
    static let maxFileBytes = 65_536

    private let file: YapCompoundFile

    /// - Parameter directory: the App Group container, `YapSharedStore.containerURL`.
    public init(directory: URL) {
        file = YapCompoundFile(directory: directory, name: Self.fileName, maxBytes: Self.maxFileBytes)
    }

    // `isPrivacyLocked` is evaluated once this has the file to itself, so pass the setting
    // and not a copy of it. Privacy Lock switched on while a call waits its turn then still
    // counts, and a quote written just before is deleted by the `clear()` that follows.

    /// Keeps `text` as the one quote on offer, in place of any before it. With Privacy Lock
    /// on, or nothing to quote, the buffer is left empty. A quote over the limit is cut short
    /// and ends in "…".
    @discardableResult
    public func mark(
        text: String, speaker: String?, isPrivacyLocked: @autoclosure () -> Bool, now: Date = Date()
    ) -> Bool {
        let text = Self.bounded(text, toBytes: YapQuoteChip.maxTextBytes)
        let name = Self.bounded(speaker ?? "", toBytes: YapQuoteChip.maxSpeakerBytes)
        let chip = YapQuoteChip(text: text, speaker: name.isEmpty ? nil : name, markedAt: now)
        let isWritten = file.withLock { () -> Bool in
            if !isPrivacyLocked(), !text.isEmpty, let data = try? JSONEncoder().encode(chip), file.write(data) {
                return true
            }
            // An older quote must not stand in for the one that was not saved.
            file.remove()
            return false
        }
        if isWritten == nil { file.remove() }
        return isWritten ?? false
    }

    /// Whether there is a quote to show a chip for. One that has expired, or that Privacy
    /// Lock now covers, is deleted here.
    public func hasChip(now: Date = Date(), isPrivacyLocked: @autoclosure () -> Bool) -> Bool {
        let found = file.withLock { () -> Bool in
            if !isPrivacyLocked() {
                switch file.read() {
                case .missing, .unreadable: return false
                case .oversized: break
                case .data(let data): if Self.freshChip(in: data, at: now) != nil { return true }
                }
            }
            file.remove()
            return false
        }
        if found == nil, isPrivacyLocked() { file.remove() }
        return found ?? false
    }

    /// The quote, once. It is deleted before it is handed over, so of two processes asking
    /// at the same moment one gets it; and if it cannot be deleted, neither does.
    public func consumeChip(now: Date = Date(), isPrivacyLocked: @autoclosure () -> Bool) -> YapQuoteChip? {
        let taken = file.withLock { () -> YapQuoteChip? in
            let contents = file.read()
            guard file.remove(), !isPrivacyLocked(), case .data(let data) = contents else { return nil }
            return Self.freshChip(in: data, at: now)
        }
        if taken == nil, isPrivacyLocked() { file.remove() }
        return taken ?? nil
    }

    /// Call after Privacy Lock is switched on, and when a chip's minute is up. Waits its turn
    /// like everything else here, so no quote being written or read slips past it.
    ///
    /// `false` when it could not have its turn. The quote is deleted even then, but one being
    /// written at that moment may remain, until its minute is up or this is called again.
    @discardableResult
    public func clear() -> Bool {
        if let isGone = file.withLock({ file.remove() }) { return isGone }
        file.remove()
        return false
    }

    private static func freshChip(in data: Data, at now: Date) -> YapQuoteChip? {
        guard let chip = try? JSONDecoder().decode(YapQuoteChip.self, from: data),
              chip.isWithinLimits, chip.isFresh(at: now) else { return nil }
        return chip
    }

    /// Trimmed, and cut between two characters when it is too long. Empty when not even one
    /// character fits.
    private static func bounded(_ text: String, toBytes limit: Int) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count > limit else { return text }
        var room = limit - "…".utf8.count
        let kept = text.prefix { character in
            room -= character.utf8.count
            return room >= 0
        }.trimmingCharacters(in: .whitespacesAndNewlines)
        return kept.isEmpty ? "" : kept + "…"
    }
}
