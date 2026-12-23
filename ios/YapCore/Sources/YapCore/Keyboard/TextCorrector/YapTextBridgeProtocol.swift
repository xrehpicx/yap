import Foundation

// MARK: - Field traits

/// The keyboard a text field asked for, mirroring the system's keyboard types by raw value.
public enum YapKeyboardKind: String, CaseIterable, Sendable {
    case `default`
    case asciiCapable
    case numbersAndPunctuation
    case url
    case numberPad
    case phonePad
    case namePhonePad
    case emailAddress
    case decimalPad
    case twitter
    case webSearch
    case asciiCapableNumberPad

    /// Maps `UIKeyboardType.rawValue`. An unknown value is the default keyboard.
    public init(uiKeyboardTypeRawValue rawValue: Int) {
        switch rawValue {
        case 1: self = .asciiCapable
        case 2: self = .numbersAndPunctuation
        case 3: self = .url
        case 4: self = .numberPad
        case 5: self = .phonePad
        case 6: self = .namePhonePad
        case 7: self = .emailAddress
        case 8: self = .decimalPad
        case 9: self = .twitter
        case 10: self = .webSearch
        case 11: self = .asciiCapableNumberPad
        default: self = .default
        }
    }

    /// A 3x4 keypad with no letters.
    public var isNumericPad: Bool {
        self == .numberPad || self == .asciiCapableNumberPad || self == .decimalPad
    }

    public var isPhone: Bool {
        self == .phonePad || self == .namePhonePad
    }

    /// Only ASCII may be typed, so curly quotes and em dashes are out.
    public var isStrictASCII: Bool {
        self == .asciiCapable || self == .asciiCapableNumberPad
    }
}

/// Mirrors `UITextAutocapitalizationType`.
public enum YapAutocapitalizationKind: String, CaseIterable, Sendable {
    case none
    case words
    case sentences
    case allCharacters

    /// Maps `UITextAutocapitalizationType.rawValue`. `nil` and unknown values are sentences,
    /// which is what a field that says nothing gets.
    public init(uiAutocapitalizationTypeRawValue rawValue: Int?) {
        switch rawValue {
        case 0: self = .none
        case 1: self = .words
        case 3: self = .allCharacters
        default: self = .sentences
        }
    }
}

/// What the focused field told the keyboard about itself.
public struct YapTextFieldTraits: Equatable, Hashable, Sendable {
    public var keyboardKind: YapKeyboardKind
    /// `nil` when the host did not say. Treated as `.sentences`.
    public var autocapitalizationKind: YapAutocapitalizationKind?
    public var autocorrectionEnabled: Bool
    public var spellCheckingEnabled: Bool
    public var smartQuotesEnabled: Bool
    public var smartDashesEnabled: Bool
    public var smartInsertDeleteEnabled: Bool
    public var isSecureTextEntry: Bool
    /// A username, one-time code, card number, or a field that holds code or an identifier.
    public var isCodeOrIdentifierField: Bool
    public var enablesReturnKeyAutomatically: Bool

    public init(
        keyboardKind: YapKeyboardKind = .default,
        autocapitalizationKind: YapAutocapitalizationKind? = nil,
        autocorrectionEnabled: Bool = true,
        spellCheckingEnabled: Bool = true,
        smartQuotesEnabled: Bool = true,
        smartDashesEnabled: Bool = true,
        smartInsertDeleteEnabled: Bool = true,
        isSecureTextEntry: Bool = false,
        isCodeOrIdentifierField: Bool = false,
        enablesReturnKeyAutomatically: Bool = false
    ) {
        self.keyboardKind = keyboardKind
        self.autocapitalizationKind = autocapitalizationKind
        self.autocorrectionEnabled = autocorrectionEnabled
        self.spellCheckingEnabled = spellCheckingEnabled
        self.smartQuotesEnabled = smartQuotesEnabled
        self.smartDashesEnabled = smartDashesEnabled
        self.smartInsertDeleteEnabled = smartInsertDeleteEnabled
        self.isSecureTextEntry = isSecureTextEntry
        self.isCodeOrIdentifierField = isCodeOrIdentifierField
        self.enablesReturnKeyAutomatically = enablesReturnKeyAutomatically
    }

    public var resolvedAutocapitalization: YapAutocapitalizationKind {
        autocapitalizationKind ?? .sentences
    }

    /// Return is off only when the field asked for that and holds no text.
    public func isReturnEnabled(hasText: Bool) -> Bool {
        !enablesReturnKeyAutomatically || hasText
    }

    /// Return stays on while either the host or the shadow buffer knows of text, so a host
    /// that is one callback behind does not disable it under the user's thumb.
    public func isReturnEnabled(hostHasText: Bool, shadowHasText: Bool) -> Bool {
        isReturnEnabled(hasText: hostHasText || shadowHasText)
    }

    public var policy: YapKeyboardPrivacyPolicy {
        YapKeyboardPrivacyPolicy(traits: self)
    }

    /// Whether a `UITextContentType.rawValue` names a field that holds an identifier or a
    /// secret rather than prose: usernames, passwords, one-time codes and card details.
    public static func isIdentifierContentType(_ rawValue: String?) -> Bool {
        guard let rawValue, !rawValue.isEmpty else { return false }
        let value = rawValue.lowercased()
        if value.hasPrefix("cc-") { return true }
        if value.hasPrefix("cellular-") { return true }
        return ["username", "password", "new-password", "current-password", "one-time-code"]
            .contains(value)
    }
}

/// Whether a dictation may go into a field. Only into one that is known to be ordinary.
public enum YapFieldSensitivity: String, Codable, Equatable, Hashable, Sendable {
    case ordinary
    /// A password, a code, a card, a user name, or a keypad, which is where many apps have a
    /// code typed without saying that it is one.
    case restricted
    /// The field did not say all that would tell. It may be a password's.
    case unknown

    /// - Parameters:
    ///   - contentType: the raw value of the field's `UITextContentType`.
    ///   - saysAll: the field itself answered for everything that could make it a private one.
    ///     What it did say counts either way.
    public init(traits: YapTextFieldTraits, contentType: String?, saysAll: Bool) {
        if traits.policy.isRestricted || YapTextFieldTraits.isIdentifierContentType(contentType) {
            self = .restricted
        } else {
            self = saysAll ? .ordinary : .unknown
        }
    }
}

// MARK: - Privacy and keyboard-type policy

/// What the keyboard may do in a field, from its type and traits (spec section 5).
///
/// Every engine asks this rather than reading the traits itself, so the matrix lives in one
/// place.
public struct YapKeyboardPrivacyPolicy: Equatable, Hashable, Sendable {
    /// A secure field, a keypad, a phone pad, or an identifier field. Nothing typed here is
    /// remembered, predicted, corrected or shadowed.
    public let isRestricted: Bool
    /// The QuickType bar may show candidates.
    public let allowsPredictions: Bool
    /// A finished word may be replaced automatically.
    public let allowsAutocorrection: Bool
    /// Spell-checker guesses may drive an automatic replacement.
    public let allowsSpellcheckCorrection: Bool
    /// Curly quotes or smart dashes may apply at all.
    public let allowsSmartPunctuation: Bool
    public let allowsSmartQuotes: Bool
    public let allowsSmartDashes: Bool
    public let allowsDoubleSpacePeriod: Bool
    public let allowsAutoCap: Bool
    /// Key hit testing may lean toward the likelier next letter.
    public let allowsAdaptiveLanguageScoring: Bool
    public let allowsNextWordPrediction: Bool
    /// Learned updates and anything written to disk.
    public let allowsLearning: Bool
    /// The RAM-only shadow buffer may hold what was typed.
    public let allowsShadowBuffer: Bool
    /// Twitter fields: corrections need a higher score, and handles and hashtags are left alone.
    public let usesConservativeCorrection: Bool

    public init(traits: YapTextFieldTraits) {
        let kind = traits.keyboardKind
        let restricted = traits.isSecureTextEntry || traits.isCodeOrIdentifierField
            || kind.isNumericPad || kind.isPhone
        let isProse: Bool
        switch kind {
        case .default, .asciiCapable, .webSearch, .twitter, .numbersAndPunctuation:
            isProse = !restricted
        case .url, .emailAddress, .numberPad, .phonePad, .namePhonePad, .decimalPad,
             .asciiCapableNumberPad:
            isProse = false
        }

        isRestricted = restricted
        allowsPredictions = isProse
        allowsAutocorrection = isProse && traits.autocorrectionEnabled
        allowsSpellcheckCorrection = isProse && traits.autocorrectionEnabled
            && traits.spellCheckingEnabled

        let smart = isProse && !kind.isStrictASCII
        allowsSmartPunctuation = smart
        allowsSmartQuotes = smart && traits.smartQuotesEnabled
        allowsSmartDashes = smart && traits.smartDashesEnabled

        allowsDoubleSpacePeriod = isProse && (kind == .default || kind == .asciiCapable)
        allowsAutoCap = isProse && kind != .numbersAndPunctuation
        allowsAdaptiveLanguageScoring = isProse && traits.autocorrectionEnabled
            && !kind.isStrictASCII && kind != .numbersAndPunctuation
        allowsNextWordPrediction = isProse
        allowsLearning = isProse
        allowsShadowBuffer = !restricted
        usesConservativeCorrection = kind == .twitter
    }
}

// MARK: - Text input bridge

/// The text field as the keyboard sees it.
///
/// The extension forwards this to `UITextDocumentProxy`; the in-app sandbox and the tests
/// use `YapInMemoryTextBridge`. Contexts are whatever the host reports, so they may be
/// stale, `nil` or truncated: go through `YapTextShadowEngine` before deciding anything.
public protocol YapTextInputBridge {
    var documentContextBeforeInput: String? { get }
    var documentContextAfterInput: String? { get }
    var selectedText: String? { get }
    var hasText: Bool { get }
    /// Changes when the focused document changes. `UITextDocumentProxy.documentIdentifier`.
    var documentIdentifier: String? { get }
    func insertText(_ text: String)
    func deleteBackward()
    /// Moves the cursor by UTF-16 code units, as `UITextDocumentProxy` does.
    func adjustTextPosition(byCharacterOffset offset: Int)
    /// Text can be handed over as marked. Whether an app then does with it what it should is
    /// another matter: `YapLiveInkEngine`.
    var supportsMarkedText: Bool { get }
    /// Puts provisional text at the cursor, in the place of what was marked before. The app
    /// draws it, underlined as a rule.
    ///
    /// - Parameter selectedRange: within `markedText`, in UTF-16 code units.
    func setMarkedText(_ markedText: String, selectedRange: NSRange)
    /// What is marked stays, as ordinary text.
    func unmarkText()
}

/// A field that knows nothing of marked text is never given any.
public extension YapTextInputBridge {
    var supportsMarkedText: Bool { false }
    func setMarkedText(_ markedText: String, selectedRange: NSRange) {}
    func unmarkText() {}
}

/// A text field held in memory, with a cursor and an optional selection.
///
/// It behaves like a well-mannered host: contexts are always current. Tests wrap it to
/// reproduce the hosts that are not.
public final class YapInMemoryTextBridge: YapTextInputBridge {
    public private(set) var textBeforeCursor: String
    public private(set) var selection: String
    public private(set) var textAfterCursor: String
    public var documentIdentifier: String?
    /// Report an empty context as `nil`, as the system proxy does in an empty field.
    public var reportsNilForEmptyContext = false
    /// Report at most this many grapheme clusters on either side of the cursor.
    public var contextWindow: Int?
    /// When set, inserts that would make the text longer than this are dropped, like a field
    /// with a maximum length.
    public var maximumLength: Int?

    public private(set) var insertCallCount = 0
    public private(set) var deleteCallCount = 0
    public private(set) var adjustCallCount = 0
    /// The end of `textBeforeCursor`, while it is marked. Empty when nothing is.
    public private(set) var markedText = ""

    public init(
        text: String = "",
        cursorGraphemeOffset: Int? = nil,
        documentIdentifier: String? = "yap-in-memory-document"
    ) {
        let offset = min(max(0, cursorGraphemeOffset ?? text.count), text.count)
        let index = text.index(text.startIndex, offsetBy: offset)
        textBeforeCursor = String(text[..<index])
        selection = ""
        textAfterCursor = String(text[index...])
        self.documentIdentifier = documentIdentifier
    }

    /// The whole document.
    public var text: String {
        textBeforeCursor + selection + textAfterCursor
    }

    /// The cursor, or the start of the selection, in UTF-16 units from the start.
    public var cursorUTF16Offset: Int {
        textBeforeCursor.utf16.count
    }

    /// The cursor, or the start of the selection, in grapheme clusters from the start.
    public var cursorGraphemeOffset: Int {
        textBeforeCursor.count
    }

    /// Replaces the document and places the cursor, as a host does when it rewrites its field.
    public func setText(_ text: String, cursorGraphemeOffset: Int? = nil) {
        let offset = min(max(0, cursorGraphemeOffset ?? text.count), text.count)
        let index = text.index(text.startIndex, offsetBy: offset)
        textBeforeCursor = String(text[..<index])
        selection = ""
        textAfterCursor = String(text[index...])
        markedText = ""
    }

    /// Moves the cursor to a grapheme offset, as a tap in the field does.
    public func moveCursor(toGraphemeOffset offset: Int) {
        setText(text, cursorGraphemeOffset: offset)
    }

    /// Selects `length` grapheme clusters starting at the cursor.
    public func selectForward(graphemes length: Int) {
        let whole = selection + textAfterCursor
        let count = min(max(0, length), whole.count)
        let index = whole.index(whole.startIndex, offsetBy: count)
        selection = String(whole[..<index])
        textAfterCursor = String(whole[index...])
    }

    // MARK: YapTextInputBridge

    public var documentContextBeforeInput: String? {
        reported(contextWindow.map { String(textBeforeCursor.suffix($0)) } ?? textBeforeCursor)
    }

    public var documentContextAfterInput: String? {
        reported(contextWindow.map { String(textAfterCursor.prefix($0)) } ?? textAfterCursor)
    }

    public var selectedText: String? {
        selection.isEmpty ? nil : selection
    }

    public var hasText: Bool {
        !text.isEmpty
    }

    public func insertText(_ text: String) {
        insertCallCount += 1
        // As the system has it: what is typed over marked text takes its place.
        removeMarkedText()
        if let maximumLength, self.text.count - selection.count + text.count > maximumLength {
            return
        }
        selection = ""
        textBeforeCursor += text
    }

    public func deleteBackward() {
        deleteCallCount += 1
        if !selection.isEmpty {
            selection = ""
        } else if !textBeforeCursor.isEmpty {
            textBeforeCursor.removeLast()
            if !markedText.isEmpty { markedText.removeLast() }
        }
    }

    public var supportsMarkedText: Bool { true }

    public func setMarkedText(_ markedText: String, selectedRange: NSRange) {
        removeMarkedText()
        selection = ""
        textBeforeCursor += markedText
        self.markedText = markedText
    }

    public func unmarkText() { markedText = "" }

    private func removeMarkedText() {
        textBeforeCursor.removeLast(min(markedText.count, textBeforeCursor.count))
        markedText = ""
    }

    public func adjustTextPosition(byCharacterOffset offset: Int) {
        adjustCallCount += 1
        markedText = ""
        // A selection collapses to the end it is moving toward.
        if !selection.isEmpty {
            if offset >= 0 {
                textBeforeCursor += selection
            } else {
                textAfterCursor = selection + textAfterCursor
            }
            selection = ""
        }
        let whole = textBeforeCursor + textAfterCursor
        let target = min(max(0, textBeforeCursor.utf16.count + offset), whole.utf16.count)
        var index = String.Index(utf16Offset: target, in: whole)
        if index < whole.endIndex {
            // An offset that lands inside a grapheme cluster does not split it.
            index = whole.rangeOfComposedCharacterSequence(at: index).lowerBound
        }
        textBeforeCursor = String(whole[..<index])
        textAfterCursor = String(whole[index...])
    }

    private func reported(_ context: String) -> String? {
        context.isEmpty && reportsNilForEmptyContext ? nil : context
    }
}
