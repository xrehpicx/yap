import Foundation

// "Send to Keyboard": a word, a link or a number read with the camera, on its way to Yap
// Keyboard.
//
// Yap cannot type into another app. What it can do is leave the text in the App Group, where
// Yap Keyboard finds it and offers it as a chip the next time it is on screen. So the app only
// ever says "Ready on your keyboard", and never that something was inserted.
//
//   Written by   Yap: live Scan, and text selected on a photo (`offerIncomingChip`)
//   Read by      Yap Keyboard (`incomingChip`), which clears it once it is used or waved away
//                (`clearIncomingChip`)
//   Kept in      one file in the shared container, for `lifetime`. The next one replaces it.
//
// The text is never logged. This file is linked into the keyboard and imports Foundation alone.

/// One thing the user sent to Yap Keyboard.
public struct YapIncomingChipPayload: Codable, Equatable, Identifiable, Sendable {
    /// What the text is, for the chip's symbol. A kind from a newer build reads as text.
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case text
        case link
        case phone
        case email
        case amount
        case code

        public init(from decoder: Decoder) throws {
            self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .text
        }

        public var symbolName: String {
            switch self {
            case .text: return "text.viewfinder"
            case .link: return "link"
            case .phone: return "phone"
            case .email: return "envelope"
            case .amount: return "dollarsign.circle"
            case .code: return "qrcode.viewfinder"
            }
        }
    }

    /// Where it was read.
    public enum Source: String, Codable, Sendable {
        case liveScan
        case photo

        public init(from decoder: Decoder) throws {
            self = Source(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .photo
        }
    }

    public static let currentVersion = 1
    /// The most text one chip carries. A page is copied, not typed.
    public static let maxCharacters = 2_000
    /// How long it waits for the keyboard. What was scanned an hour ago is not what the user
    /// is typing now.
    public static let lifetime: TimeInterval = 10 * 60
    /// What the app says once it is there. It never says "inserted": see above.
    public static let confirmation = "Ready on your keyboard"

    public let version: Int
    public let id: UUID
    public let text: String
    public let kind: Kind
    public let source: Source
    public let createdAt: Date

    /// `nil` when there is nothing in `text` to type.
    public init?(
        text: String,
        kind: Kind? = nil,
        source: Source,
        id: UUID = UUID(),
        createdAt: Date = Date()
    ) {
        guard let clean = Self.clean(text) else { return nil }
        self.version = Self.currentVersion
        self.id = id
        self.text = clean
        self.kind = kind ?? YapScannedText.kind(of: clean)
        self.source = source
        self.createdAt = createdAt
    }

    /// Cleaned again on the way in: the file may have been written by another build.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? Self.currentVersion
        id = try c.decode(UUID.self, forKey: .id)
        guard let clean = Self.clean(try c.decode(String.self, forKey: .text)) else {
            throw DecodingError.dataCorruptedError(forKey: .text, in: c, debugDescription: "Nothing to type")
        }
        text = clean
        kind = (try? c.decodeIfPresent(Kind.self, forKey: .kind)) ?? .text
        source = (try? c.decodeIfPresent(Source.self, forKey: .source)) ?? .photo
        createdAt = try c.decode(Date.self, forKey: .createdAt)
    }

    /// Still worth offering. One from the future was written under another clock.
    public func isCurrent(at now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince(createdAt)
        return age < Self.lifetime && age > -60
    }

    /// One line for the chip itself.
    public var label: String {
        YapVisualOCRText.shortened(text.split(whereSeparator: \.isWhitespace).joined(separator: " "), limit: 42)
    }

    /// The text as it was read, without what a keyboard must not type: control characters and
    /// the invisible marks that turn text around. Line breaks stay.
    static func clean(_ text: String) -> String? {
        var kept = String.UnicodeScalarView()
        for scalar in text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars {
            if scalar == "\n" || scalar == "\t" {
                kept.append(scalar)
                continue
            }
            switch scalar.value {
            case 0x202A...0x202E, 0x2066...0x2069, 0x200E, 0x200F, 0xFEFF, 0xFFFC:
                continue
            default:
                if scalar.properties.generalCategory != .control { kept.append(scalar) }
            }
        }
        let trimmed = String(kept).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(maxCharacters))
    }
}

public extension YapSharedStore {
    /// The chip's file in the shared container.
    static let incomingChipFilename = "yap.shared.incomingChip.v1.json"

    /// Leaves `payload` for Yap Keyboard, in place of whatever waited there. Returns whether
    /// it can be read back: only then does the app say it is ready.
    @discardableResult
    func offerIncomingChip(_ payload: YapIncomingChipPayload) -> Bool {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        guard let data = try? encoder.encode(payload),
              (try? writeFile(data, named: Self.incomingChipFilename)) != nil,
              storedIncomingChip()?.id == payload.id else { return false }
        postIfNotifying(.storeUpdated)
        return true
    }

    /// What waits for the keyboard. `nil` when nothing does, or it has waited too long.
    func incomingChip(now: Date = Date()) -> YapIncomingChipPayload? {
        storedIncomingChip().flatMap { $0.isCurrent(at: now) ? $0 : nil }
    }

    /// The keyboard typed it, or the user waved it away. With `id`, only if that is still the
    /// one waiting: another may have been sent since. `nil` clears whatever is there.
    func clearIncomingChip(id: UUID? = nil) {
        if let id, let stored = storedIncomingChip(), stored.id != id { return }
        // Written over and not unlinked: the store has no way to delete one file by name, and
        // an empty file holds nothing.
        guard (try? readFile(named: Self.incomingChipFilename))?.isEmpty == false else { return }
        try? writeFile(Data(), named: Self.incomingChipFilename)
        postIfNotifying(.storeUpdated)
    }

    private func storedIncomingChip() -> YapIncomingChipPayload? {
        guard let data = try? readFile(named: Self.incomingChipFilename), !data.isEmpty else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(YapIncomingChipPayload.self, from: data)
    }
}

/// What a piece of text read by the camera is, and so what can be done with it.
public enum YapScannedText {
    public enum Action: Equatable, Sendable {
        case openLink(URL)
        case call(URL)
        case email(URL)
        case splitReceipt

        public var title: String {
            switch self {
            case .openLink: return "Open Link"
            case .call: return "Call"
            case .email: return "Email"
            case .splitReceipt: return "Split Receipt"
            }
        }

        public var symbolName: String {
            switch self {
            case .openLink: return "safari"
            case .call: return "phone"
            case .email: return "envelope"
            case .splitReceipt: return "person.2"
            }
        }

        public var url: URL? {
            switch self {
            case .openLink(let url), .call(let url), .email(let url): return url
            case .splitReceipt: return nil
            }
        }
    }

    public static func kind(of text: String, isBarcode: Bool = false) -> YapIncomingChipPayload.Kind {
        switch action(for: text) {
        case .openLink: return .link
        case .call: return .phone
        case .email: return .email
        case .splitReceipt, nil: break
        }
        if isBarcode { return .code }
        return isAmount(text) ? .amount : .text
    }

    /// The one thing there is to do with `text` besides typing or copying it. Only when it is
    /// all of the text: a sentence with a link in it is a sentence.
    public static func action(for text: String) -> Action? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf16.count <= 2_048, !text.contains("\n"),
              let detector = try? NSDataDetector(
                  types: NSTextCheckingResult.CheckingType.link.rawValue
                      | NSTextCheckingResult.CheckingType.phoneNumber.rawValue
              ) else { return nil }
        let whole = NSRange(location: 0, length: text.utf16.count)
        guard let match = detector.firstMatch(in: text, options: [], range: whole), match.range == whole else { return nil }
        if let number = match.phoneNumber {
            let digits = number.filter { $0.isASCII && ($0.isNumber || $0 == "+") }
            // Four digits are a year or a room, not somebody to call.
            guard digits.filter(\.isNumber).count >= 7 else { return nil }
            return URL(string: "tel:\(digits)").map(Action.call)
        }
        guard let url = match.url, let scheme = url.scheme?.lowercased() else { return nil }
        switch scheme {
        case "http", "https": return .openLink(url)
        case "mailto": return .email(url)
        // Nothing else a camera has read is opened: a code can hold any scheme there is.
        default: return nil
        }
    }

    /// `$42.10`, `42,10 €`, `TOTAL 42.10`.
    static func isAmount(_ text: String) -> Bool {
        text.range(
            of: #"^(?:[\p{L} :]{0,16})?\p{Sc}?\s?\d{1,3}(?:[ ,.]?\d{3})*[.,]\d{2}\s?\p{Sc}?$"#,
            options: .regularExpression
        ) != nil
    }
}
