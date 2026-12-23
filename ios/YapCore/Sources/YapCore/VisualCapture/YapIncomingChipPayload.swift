import Foundation

// What a piece of text read by the camera is, and so what can be done with it.
// `YapIncomingChipPayload` itself lives in `Keyboard/Incoming/YapIncomingChipEngine.swift` so
// Camera Scan, Photo Viewer, and Yap Keyboard share one App Group store and Privacy Lock policy.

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
