import Foundation

/// Text selected on a paired Mac, on its way to Yap Keyboard.
///
/// It is offered for two minutes and then it is gone. The text is cut to `maximumCharacters`
/// however the payload was made, so one decoded from the network is no longer than one made
/// here.
public struct YapReachSelectionPayload: YapVoiceMagicSnapshot, Equatable {
    public static let fileName = "yap.shared.reachSelection.v1.json"
    public static let maximumFileBytes = 64_000

    public static let maximumCharacters = 500
    public static let defaultTTLSeconds: TimeInterval = 120
    /// A sender cannot ask for longer than this.
    public static let maximumTTLSeconds: TimeInterval = 600
    public static let previewCharacters = 28
    /// The Mac's clock may be this far ahead of the iPhone's.
    static let clockTolerance: TimeInterval = 30

    public let text: String
    public let sourceMacName: String
    public let capturedAt: Date
    public let ttlSeconds: TimeInterval
    /// Characters in `text`, after it was cut: what inserting it adds.
    public let charCount: Int
    /// More was selected on the Mac than `text` holds.
    public let isTruncated: Bool

    public init(
        text: String,
        sourceMacName: String,
        capturedAt: Date = Date(),
        ttlSeconds: TimeInterval = YapReachSelectionPayload.defaultTTLSeconds
    ) {
        self.init(text: text, sourceMacName: sourceMacName, capturedAt: capturedAt, ttlSeconds: ttlSeconds, wasTruncated: false)
    }

    private init(text: String, sourceMacName: String, capturedAt: Date, ttlSeconds: TimeInterval, wasTruncated: Bool) {
        let kept = String(text.prefix(Self.maximumCharacters))
        self.text = kept
        self.sourceMacName = String(sourceMacName.prefix(64))
        self.capturedAt = capturedAt
        self.ttlSeconds = ttlSeconds.isFinite ? min(max(ttlSeconds, 0), Self.maximumTTLSeconds) : 0
        self.charCount = kept.count
        self.isTruncated = wasTruncated || text.count > Self.maximumCharacters
    }

    private enum CodingKeys: String, CodingKey {
        case text, sourceMacName, capturedAt, ttlSeconds, charCount, isTruncated
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            text: try values.decode(String.self, forKey: .text),
            sourceMacName: try values.decodeIfPresent(String.self, forKey: .sourceMacName) ?? "",
            capturedAt: try values.decode(Date.self, forKey: .capturedAt),
            ttlSeconds: try values.decodeIfPresent(TimeInterval.self, forKey: .ttlSeconds) ?? Self.defaultTTLSeconds,
            wasTruncated: try values.decodeIfPresent(Bool.self, forKey: .isTruncated) ?? false
        )
    }

    /// From the second its time is up. One dated in the future has expired as well: its age
    /// cannot be told.
    public func isExpired(now: Date) -> Bool {
        let age = now.timeIntervalSince(capturedAt)
        return age >= ttlSeconds || age < -Self.clockTolerance
    }

    /// This payload when it may be shown and inserted: not with Privacy Lock on, not in a
    /// sensitive field, not once it has expired, and not when there is nothing in it.
    public func visiblePayload(isPrivacyLocked: Bool, isSensitiveField: Bool, now: Date) -> YapReachSelectionPayload? {
        guard !isPrivacyLocked, !isSensitiveField, !isExpired(now: now),
              text.contains(where: { !$0.isWhitespace }) else { return nil }
        return self
    }

    /// The start of the text on one line, for a chip. Line breaks are spaces, and characters
    /// that do not print or that turn the direction of the line are left out.
    public var chipPreview: String {
        let printable = text.unicodeScalars.filter { scalar in
            if scalar.properties.isWhitespace { return true }
            // The joiner is what holds a family emoji together.
            if scalar == "\u{200D}" || scalar == "\u{200C}" { return true }
            return scalar.properties.generalCategory != .control && scalar.properties.generalCategory != .format
        }
        let line = String(String.UnicodeScalarView(printable)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard line.count > Self.previewCharacters else { return isTruncated ? line + "…" : line }
        let start = line.prefix(Self.previewCharacters)
        return (start.last == " " ? String(start.dropLast()) : String(start)) + "…"
    }
}
