import CoreGraphics
import Foundation

/// What a field says it is for: `UITextContentType`, as far as the keyboard cares.
public enum YapTextContentKind: String, CaseIterable, Codable, Sendable {
    case emailAddress
    case username
    case url
    case telephoneNumber
    case oneTimeCode
    case password
    case newPassword
    case creditCardNumber

    /// From `UITextContentType.rawValue`. `nil` for one that changes nothing here.
    public init?(uiTextContentTypeRawValue rawValue: String?) {
        switch rawValue?.lowercased() {
        case "email", "emailaddress": self = .emailAddress
        case "username": self = .username
        case "url": self = .url
        case "tel", "telephonenumber": self = .telephoneNumber
        case "one-time-code", "onetimecode": self = .oneTimeCode
        case "password": self = .password
        case "new-password", "newpassword": self = .newPassword
        case "cc-number", "creditcardnumber": self = .creditCardNumber
        default: return nil
        }
    }

    /// What is typed here is nobody's business: no clipboard, no dictations, no recents.
    public var isSensitive: Bool {
        switch self {
        case .oneTimeCode, .password, .newPassword, .creditCardNumber: return true
        case .emailAddress, .username, .url, .telephoneNumber: return false
        }
    }
}

/// How the keyboard suits itself to the field it is typing into.
public struct YapFieldContextSpec: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case text
        case email
        case url
        case webSearch
        case numpad
    }

    /// Something to tap in the bar over the keys.
    public struct Chip: Equatable, Identifiable, Sendable {
        public enum Role: String, Sendable {
            /// Types a few characters where the cursor is.
            case fragment
            /// The user's own address, whole.
            case savedEmail
        }

        public var role: Role
        public var text: String

        public var id: String { "\(role.rawValue):\(text)" }
    }

    public let kind: Kind
    /// The typing keys the bottom row has besides Space, left to right.
    public let bottomRowKeys: [String]
    /// The bar's chips, left to right. What is a key in the bottom row is not here again.
    public let chips: [Chip]
    /// The keypad, for a field that has one.
    public let numpad: YapNumpadGrid?
    /// Whether the clipboard, dictation and sticker drawers may be opened here.
    public let allowsPersonalDrawers: Bool

    /// - Parameters:
    ///   - savedEmail: the address the user has chosen to offer. Left out when it does not
    ///     look like one, and with Privacy Lock on.
    ///   - decimalSeparator: the locale's.
    public static func resolve(
        keyboardType: YapKeyboardType,
        contentKind: YapTextContentKind? = nil,
        savedEmail: String? = nil,
        isPrivacyLocked: Bool = false,
        decimalSeparator: String = "."
    ) -> YapFieldContextSpec {
        let kind = kind(keyboardType, contentKind)
        let bottomRowKeys: [String]
        var chips: [Chip] = []
        switch kind {
        case .email:
            bottomRowKeys = ["@", ".", ".com"]
            if !isPrivacyLocked, let email = usableEmail(savedEmail) {
                chips.append(Chip(role: .savedEmail, text: email))
            }
        case .url, .webSearch:
            bottomRowKeys = ["/", ".", ".com"]
            if kind == .url { chips = ["https://", "www."].map { Chip(role: .fragment, text: $0) } }
        case .text:
            bottomRowKeys = keyboardType == .twitter ? ["@", "#"] : []
        case .numpad:
            bottomRowKeys = []
        }
        return YapFieldContextSpec(
            kind: kind,
            bottomRowKeys: bottomRowKeys,
            chips: chips,
            numpad: kind == .numpad ? YapNumpadGrid(keyboardType: keyboardType, decimalSeparator: decimalSeparator) : nil,
            allowsPersonalDrawers: !isPrivacyLocked && contentKind?.isSensitive != true
        )
    }

    /// The keyboard type decides where it says anything. A plain keyboard in a field that
    /// says it is for an address or a link gets those keys too. What the field is for never
    /// takes the letters away: a phone number can have an extension in words.
    private static func kind(_ type: YapKeyboardType, _ content: YapTextContentKind?) -> Kind {
        switch type {
        case .numberPad, .asciiCapableNumberPad, .decimalPad, .phonePad: return .numpad
        case .emailAddress: return .email
        case .URL: return .url
        case .webSearch: return .webSearch
        case .default, .asciiCapable:
            switch content {
            case .emailAddress: return .email
            case .url: return .url
            default: return .text
            }
        case .numbersAndPunctuation, .namePhonePad, .twitter: return .text
        }
    }

    private static func usableEmail(_ text: String?) -> String? {
        guard let email = text?.trimmingCharacters(in: .whitespacesAndNewlines), email.utf8.count <= 254,
              !email.contains(where: \.isWhitespace) else { return nil }
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."),
              !parts[1].hasPrefix("."), !parts[1].hasSuffix(".") else { return nil }
        return email
    }
}

/// A keypad laid out as a phone's is: `1 2 3` at the top, and `0` between two others at the
/// foot.
public struct YapNumpadGrid: Equatable, Sendable {
    public enum Key: Hashable, Sendable {
        case digit(String)
        case decimalSeparator(String)
        /// `+` on a tap; `*` and `#` on a hold.
        case phoneSymbols
        case delete
        case blank

        /// What a tap types. `nil` for Delete and for the blank.
        public var output: String? {
            switch self {
            case .digit(let text), .decimalSeparator(let text): return text
            case .phoneSymbols: return "+"
            case .delete, .blank: return nil
            }
        }

        /// What a hold offers, the tap's own first.
        public var alternates: [String] { self == .phoneSymbols ? ["+", "*", "#"] : [] }
    }

    public static let columns = 3
    /// Four rows of three.
    public let rows: [[Key]]

    /// `nil` for a keyboard type that is not a keypad.
    public init?(keyboardType: YapKeyboardType, decimalSeparator: String = ".") {
        let corner: Key
        switch keyboardType {
        case .numberPad, .asciiCapableNumberPad: corner = .blank
        case .decimalPad: corner = .decimalSeparator(decimalSeparator.isEmpty ? "." : decimalSeparator)
        case .phonePad: corner = .phoneSymbols
        default: return nil
        }
        rows = [["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"]].map { $0.map(Key.digit) }
            + [[corner, .digit("0"), .delete]]
    }

    /// Where each key goes in `area`, row by row as `rows` has them. Empty where there is no
    /// room.
    public func frames(in area: CGRect, spacing: CGFloat) -> [[CGRect]] {
        let columns = CGFloat(Self.columns)
        let count = CGFloat(rows.count)
        let spacing = spacing.isFinite ? max(spacing, 0) : 0
        let width = (area.width - (columns - 1) * spacing) / columns
        let height = (area.height - (count - 1) * spacing) / count
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return [] }
        return rows.indices.map { row in
            rows[row].indices.map { column in
                CGRect(
                    x: area.minX + CGFloat(column) * (width + spacing),
                    y: area.minY + CGFloat(row) * (height + spacing),
                    width: width, height: height
                )
            }
        }
    }
}
