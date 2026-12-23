import Foundation

// The one chip at the start of the keyboard's bar: something from elsewhere that can be typed
// with one tap. It is a link, a number or a code that was just copied, text that Yap read off
// a picture or was asked to send here, or what was last dictated on the Mac. There is never
// more than one, and the newest wins.
//
// What is on the clipboard is not read for it. iOS says what kind of thing is there without
// showing it, and without telling the user that it was pasted; the thing itself is asked for
// when the chip is tapped.

// MARK: - Text Yap hands to the keyboard

public enum YapIncomingChipOrigin: String, Codable, CaseIterable, Sendable {
    /// Read off the camera.
    case scanText
    /// "Send to Keyboard", from anywhere in Yap.
    case sendToKeyboard
    /// Read off a photo that was just taken.
    case snapPaste

    /// It was read off a picture, and feels like it when it goes in.
    public var isFromPicture: Bool { self != .sendToKeyboard }

    /// How long it is offered at most.
    public var lifetime: TimeInterval { self == .snapPaste ? 90 : 5 * 60 }
}

/// What Yap leaves in the App Group for the keyboard to offer.
public struct YapIncomingChipPayload: Codable, Equatable, Sendable, Identifiable, CustomStringConvertible, CustomDebugStringConvertible {
    /// What scanned or selected text is, for the chip's symbol. A kind from a newer build reads as text.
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

    /// Where scanned or selected text was read.
    public enum Source: String, Codable, Sendable {
        case liveScan
        case photo

        public init(from decoder: Decoder) throws {
            self = Source(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .photo
        }
    }

    /// Longer texts are not offered.
    public static let maximumBytes = 16 * 1_024
    /// The most text one scanned chip carries. A page is copied, not typed.
    public static let maxCharacters = 2_000
    /// How long a scanned/sent chip waits for the keyboard.
    public static let lifetime: TimeInterval = YapIncomingChipOrigin.scanText.lifetime
    /// What the app says once it is there. It never says "inserted": Yap cannot type into another app.
    public static let confirmation = "Ready on your keyboard"

    public var id: UUID
    public var text: String
    public var origin: YapIncomingChipOrigin
    public var kind: Kind?
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        text: String,
        origin: YapIncomingChipOrigin,
        kind: Kind? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.text = text
        self.origin = origin
        self.kind = kind
        self.createdAt = createdAt
    }

    /// `nil` when there is nothing in `text` to type. Cleans control and bidi marks and caps at `maxCharacters`.
    public init?(
        text: String,
        kind: Kind? = nil,
        source: Source,
        id: UUID = UUID(),
        createdAt: Date = Date()
    ) {
        guard let clean = Self.clean(text) else { return nil }
        self.id = id
        self.text = clean
        self.origin = source == .liveScan ? .scanText : .sendToKeyboard
        self.kind = kind ?? YapScannedText.kind(of: clean)
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        let rawText = try c.decode(String.self, forKey: .text)
        if let decodedOrigin = try c.decodeIfPresent(YapIncomingChipOrigin.self, forKey: .origin) {
            origin = decodedOrigin
            text = rawText
            kind = try? c.decodeIfPresent(Kind.self, forKey: .kind)
        } else {
            guard let clean = Self.clean(rawText) else {
                throw DecodingError.dataCorruptedError(forKey: .text, in: c, debugDescription: "Nothing to type")
            }
            let decodedSource = (try? c.decodeIfPresent(Source.self, forKey: .source)) ?? .photo
            origin = decodedSource == .liveScan ? .scanText : .sendToKeyboard
            text = clean
            kind = (try? c.decodeIfPresent(Kind.self, forKey: .kind)) ?? .text
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(text, forKey: .text)
        try c.encode(origin, forKey: .origin)
        try c.encodeIfPresent(kind, forKey: .kind)
        try c.encode(createdAt, forKey: .createdAt)
    }

    private enum CodingKeys: String, CodingKey {
        case id, text, origin, kind, source, createdAt
    }

    public var source: Source { origin == .scanText ? .liveScan : .photo }

    public var expiresAt: Date { createdAt.addingTimeInterval(origin.lifetime) }

    /// Still worth offering. One from the future was written under another clock.
    public func isCurrent(at now: Date = Date()) -> Bool { isFresh(at: now) }

    /// One line for a preview chip.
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

    /// It has something to type, and is no longer than what can be offered.
    public var isUsable: Bool {
        !YapEditLearnSensitivity.isTooLong(text, limit: Self.maximumBytes)
            && text.contains { !$0.isWhitespace }
            && !text.unicodeScalars.contains {
                $0.properties.generalCategory == .control && $0 != "\n" && $0 != "\r" && $0 != "\t"
            }
    }

    /// A clock that was set back does not make it last longer.
    public func isFresh(at now: Date) -> Bool { now < expiresAt && now >= createdAt.addingTimeInterval(-30) }

    /// Never the words, so that none of them ends up in a log.
    public var description: String { "YapIncomingChipPayload(\(origin.rawValue), \(text.utf8.count) bytes)" }
    public var debugDescription: String { description }
}

// MARK: - The clipboard

/// What iOS says is on the clipboard, without showing it.
public enum YapClipboardPattern: String, CaseIterable, Sendable {
    case webURL
    case phoneNumber
    case number
}

/// What the chip offers to paste.
public enum YapClipboardOffer: String, CaseIterable, Sendable {
    case link
    case number
    case code

    public var title: String {
        switch self {
        case .link: return "Paste link"
        case .number: return "Paste number"
        case .code: return "Paste code"
        }
    }

    public var symbolName: String {
        switch self {
        case .link: return "link"
        case .number: return "number"
        case .code: return "lock.rectangle"
        }
    }

    /// The part of what was copied that the chip said it would paste. All of it, where that is
    /// what it is: nobody is given less than they copied without having been told.
    public func text(in copied: String) -> String? {
        let copied = copied.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !copied.isEmpty, !YapEditLearnSensitivity.isTooLong(copied, limit: YapIncomingChipPayload.maximumBytes)
        else { return nil }
        switch self {
        case .link:
            guard copied.contains(where: \.isWhitespace) else { return copied }
            return Self.first(.link, in: copied)
        case .number:
            guard copied.contains(where: \.isLetter) else { return copied }
            return Self.first(.phoneNumber, in: copied) ?? copied
        case .code:
            guard copied.contains(where: \.isWhitespace) else { return copied }
            // "123 456" is one code, and "Your code is 482913." has one in it.
            if copied.allSatisfy({ $0.isNumber || $0.isWhitespace }) { return copied.filter(\.isNumber) }
            let codes = copied.split { !$0.isNumber }.filter { (4...8).contains($0.count) }
            return codes.count == 1 ? String(codes[0]) : copied
        }
    }

    private static func first(_ type: NSTextCheckingResult.CheckingType, in text: String) -> String? {
        guard let detector = try? NSDataDetector(types: type.rawValue),
              let match = detector.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        return String(text[range])
    }
}

// MARK: - Where it may be offered

/// The field the cursor is in and what is locked. What is not known is `nil`, and nothing is
/// offered then.
public struct YapIncomingChipContext: Equatable, Sendable {
    public var isPrivacyLocked: Bool?
    public var field: YapTextFieldTraits?
    /// `UITextContentType.rawValue`.
    public var contentType: String?

    public init(isPrivacyLocked: Bool?, field: YapTextFieldTraits?, contentType: String? = nil) {
        self.isPrivacyLocked = isPrivacyLocked
        self.field = field
        self.contentType = contentType
    }

    /// Never under Privacy Lock, and never in a field for a password, a card or a user name.
    /// A field for a one-time code is there to have one pasted.
    var isOpen: Bool {
        guard isPrivacyLocked == false, let field, !field.isSecureTextEntry else { return false }
        return !YapTextFieldTraits.isIdentifierContentType(contentType) && !field.isCodeOrIdentifierField || wantsCode
    }

    private var wantsCode: Bool { YapTextContentKind(uiTextContentTypeRawValue: contentType) == .oneTimeCode }

    /// What of the clipboard belongs in this field.
    func offer(for patterns: Set<YapClipboardPattern>) -> YapClipboardOffer? {
        guard isOpen, let kind = field?.keyboardKind else { return nil }
        let hasNumber = patterns.contains(.number) || patterns.contains(.phoneNumber)
        if wantsCode { return hasNumber ? .code : nil }
        if kind.isPhone { return hasNumber ? .number : nil }
        if kind.isNumericPad { return hasNumber ? .code : nil }
        switch kind {
        case .emailAddress: return nil
        case .url: return patterns.contains(.webURL) ? .link : nil
        default: return patterns.contains(.webURL) ? .link : hasNumber ? .number : nil
        }
    }

    /// Whether text from Yap belongs in this field: in any that takes prose, and in one for an
    /// address when it is one word.
    func takes(_ payload: YapIncomingChipPayload) -> Bool {
        guard isOpen, let field, !field.policy.isRestricted else { return false }
        if field.policy.allowsLearning { return true }
        return !payload.text.trimmingCharacters(in: .whitespacesAndNewlines).contains(where: \.isWhitespace)
    }
}

// MARK: - The chip

/// What the bar shows. What it would type is not in it.
public struct YapIncomingChip: Equatable, Sendable, Identifiable {
    public enum Source: Equatable, Sendable {
        case mac(YapContinueFromMacChip)
        case yap(UUID, YapIncomingChipOrigin)
        /// Which copy it was, by the clipboard's count of changes.
        case clipboard(Int, YapClipboardOffer)
    }

    public let source: Source
    public let title: String
    public let symbolName: String
    /// For VoiceOver, with `title` as its value.
    public let label: String
    public let arrivedAt: Date
    public let expiresAt: Date

    public var id: String {
        switch source {
        case .mac(let chip): return "mac:\(chip.id)"
        case .yap(let id, _): return "yap:\(id)"
        case .clipboard(let count, _): return "clipboard:\(count)"
        }
    }

    public var isFromPicture: Bool {
        if case .yap(_, let origin) = source { return origin.isFromPicture }
        return false
    }

    public init(mac chip: YapContinueFromMacChip) {
        source = .mac(chip)
        // The first words, or how much there is where those may not be shown.
        title = chip.snippet ?? "From Mac · \(chip.characterCount) characters"
        symbolName = "desktopcomputer"
        label = "Continue from Mac"
        arrivedAt = chip.expiresAt.addingTimeInterval(-YapContinueFromMacChipEngine.freshness)
        expiresAt = chip.expiresAt
    }

    init(payload: YapIncomingChipPayload) {
        source = .yap(payload.id, payload.origin)
        let found = YapEditLearnSensitivity.scan(payload.text)
        let isPlain = found.isDisjoint(with: .blocking) && !YapClipSecretScanner.findsSecret(in: payload.text)
        let snippet = isPlain ? YapContinueFromMacChipEngine.snippet(of: payload.text, found: found) : nil
        let from: String
        switch payload.origin {
        case .scanText:
            from = "Scanned Text"
            symbolName = "text.viewfinder"
        case .sendToKeyboard:
            from = "From Yap"
            symbolName = "paperplane"
        case .snapPaste:
            from = "From Photo"
            symbolName = "camera.viewfinder"
        }
        label = from
        title = snippet.flatMap { $0.isEmpty ? nil : $0 } ?? "\(from) · \(payload.text.count) characters"
        arrivedAt = payload.createdAt
        expiresAt = payload.expiresAt
    }

    init(clipboard count: Int, offer: YapClipboardOffer, seenAt: Date, expiresAt: Date) {
        source = .clipboard(count, offer)
        title = offer.title
        symbolName = offer.symbolName
        label = offer.title
        arrivedAt = seenAt
        self.expiresAt = expiresAt
    }

    /// The one that is shown: the newest. Of two from the same moment the first given.
    public static func newest(_ chips: [YapIncomingChip?]) -> YapIncomingChip? {
        chips.compactMap { $0 }.reduce(nil) { best, chip in
            guard let best else { return chip }
            return chip.arrivedAt > best.arrivedAt ? chip : best
        }
    }
}

// MARK: - The engine

/// What the keyboard keeps of the clipboard between two launches: which copy it saw last, when,
/// and whether that is done with. Nothing of what was copied.
public struct YapIncomingClipboardRecord: Codable, Equatable, Sendable {
    public var changeCount: Int
    public var seenAt: Date
    public var isHandled: Bool

    public init(changeCount: Int, seenAt: Date, isHandled: Bool = false) {
        self.changeCount = changeCount
        self.seenAt = seenAt
        self.isHandled = isHandled
    }
}

/// Decides which of the clipboard and Yap's own there is a chip for. The Mac's drafts have an
/// engine of their own, and `YapIncomingChip.newest` chooses between the two.
public struct YapIncomingChipEngine: Sendable {
    /// A copy is offered for this long after the keyboard first saw it. iOS does not say when
    /// it was made.
    public static let clipboardLifetime: TimeInterval = 3 * 60
    private static let maximumHandled = 32

    private var payload: YapIncomingChipPayload?
    private var handledPayloads: [UUID] = []
    /// Save this whenever it changes.
    public private(set) var clipboard: YapIncomingClipboardRecord?
    /// `nil` until iOS has said what is there.
    private var patterns: Set<YapClipboardPattern>?

    public init(clipboard: YapIncomingClipboardRecord? = nil) {
        self.clipboard = clipboard
    }

    // MARK: Something arrives

    /// Text from Yap, in place of what was there from it. Refused when it was used or dismissed
    /// before, is too old, or is nothing that can be typed.
    @discardableResult
    public mutating func receive(_ payload: YapIncomingChipPayload, isPrivacyLocked: Bool?, now: Date) -> Bool {
        guard isPrivacyLocked == false, payload.isUsable, payload.isFresh(at: now),
              !handledPayloads.contains(payload.id) else { return false }
        if let waiting = self.payload, waiting.createdAt > payload.createdAt { return false }
        self.payload = payload
        return true
    }

    /// The clipboard's count of changes was read, which shows nothing of what is on it.
    ///
    /// - Returns: whether iOS is to be asked what kind of thing is there.
    public mutating func clipboardIsAt(_ changeCount: Int, now: Date) -> Bool {
        if clipboard?.changeCount != changeCount {
            clipboard = YapIncomingClipboardRecord(changeCount: changeCount, seenAt: now)
            patterns = nil
        }
        return patterns == nil && isClipboardWaiting(at: now)
    }

    /// iOS answered.
    public mutating func clipboardHolds(_ patterns: Set<YapClipboardPattern>, changeCount: Int) {
        guard clipboard?.changeCount == changeCount else { return }
        self.patterns = patterns
    }

    /// The keyboard put this copy there itself, and does not offer it back.
    public mutating func noteOwnCopy(changeCount: Int, now: Date) {
        clipboard = YapIncomingClipboardRecord(changeCount: changeCount, seenAt: now, isHandled: true)
        patterns = nil
    }

    // MARK: The chip

    public mutating func chip(in context: YapIncomingChipContext, now: Date) -> YapIncomingChip? {
        if context.isPrivacyLocked != false || payload?.isFresh(at: now) == false { payload = nil }
        let own = payload.flatMap { context.takes($0) ? YapIncomingChip(payload: $0) : nil }
        var copied: YapIncomingChip?
        if let clipboard, isClipboardWaiting(at: now), let offer = context.offer(for: patterns ?? []) {
            copied = YapIncomingChip(
                clipboard: clipboard.changeCount, offer: offer, seenAt: clipboard.seenAt,
                expiresAt: clipboard.seenAt.addingTimeInterval(Self.clipboardLifetime)
            )
        }
        return YapIncomingChip.newest([own, copied])
    }

    /// When to ask again without anything else having happened.
    public func nextExpiry(after now: Date) -> Date? {
        [payload?.expiresAt, clipboard.flatMap {
            $0.isHandled ? nil : $0.seenAt.addingTimeInterval(Self.clipboardLifetime)
        }].compactMap { $0 }.filter { $0 > now }.min()
    }

    /// It was used, or the user said no. It does not come back, whatever it is.
    public mutating func finish(_ chip: YapIncomingChip) {
        switch chip.source {
        case .mac: break
        case .yap(let id, _):
            if !handledPayloads.contains(id) { handledPayloads.append(id) }
            if handledPayloads.count > Self.maximumHandled { handledPayloads.removeFirst() }
            if payload?.id == id { payload = nil }
        case .clipboard(let count, _):
            if clipboard?.changeCount == count { clipboard?.isHandled = true }
        }
    }

    /// Everything that waits is let go of: another chip was used, or refused, in its place.
    public mutating func finishAll() {
        if let payload { finish(YapIncomingChip(payload: payload)) }
        clipboard?.isHandled = true
    }

    /// The keyboard goes away. It holds no text while it is.
    public mutating func dropWaiting() { payload = nil }

    private func isClipboardWaiting(at now: Date) -> Bool {
        guard let clipboard, !clipboard.isHandled else { return false }
        let age = now.timeIntervalSince(clipboard.seenAt)
        return age >= -30 && age < Self.clipboardLifetime
    }
}

// MARK: - The App Group

public extension YapSharedStore {
    private var incomingChipFile: YapProtectedJSONFile<YapIncomingChipPayload?> {
        YapProtectedJSONFile(
            folder: YapDrawerFolder(root: containerURL, name: "KeyboardIncoming"), name: "payload.json",
            maximumBytes: 128 * 1_024
        )
    }

    /// Whether anything of the user's may be offered: Privacy Lock is known to be off.
    internal var allowsIncomingChips: Bool { !YapDrawerSharedFiles(store: self).isPrivacyLocked }

    /// For Yap: has the keyboard offer this text, in place of what it was offering before, and
    /// tells it (`storeUpdated`).
    ///
    /// - Returns: `false` when it is nothing that can be offered, or under Privacy Lock.
    @discardableResult
    func offerToKeyboard(_ payload: YapIncomingChipPayload, now: Date = Date()) throws -> Bool {
        guard payload.isUsable, payload.isFresh(at: now), allowsIncomingChips else { return false }
        try incomingChipFile.update(default: nil) { $0 = payload }
        postIfNotifying(.storeUpdated)
        return true
    }

    /// What waits for the keyboard. One that is too old, or is there under Privacy Lock, is
    /// deleted. Reads files, so not on the main thread.
    func loadIncomingChipPayload(now: Date = Date()) -> YapIncomingChipPayload? {
        guard let payload = ((try? incomingChipFile.load()) ?? nil) ?? nil else { return nil }
        guard payload.isFresh(at: now), payload.isUsable, allowsIncomingChips else {
            clearIncomingChipPayload(id: payload.id)
            return nil
        }
        return payload
    }

    /// Takes the text out, for the one keyboard that gets it. `nil` when it is gone, is another
    /// one by now, or could not be taken out: it could be typed twice then.
    func claimIncomingChipPayload(id: UUID, now: Date = Date()) -> YapIncomingChipPayload? {
        guard allowsIncomingChips else { return nil }
        var claimed: YapIncomingChipPayload?
        do {
            try incomingChipFile.update(default: nil) { stored in
                guard let payload = stored, payload.id == id else { return }
                claimed = payload
                stored = nil
            }
        } catch {
            return nil
        }
        guard let claimed, claimed.isFresh(at: now) else { return nil }
        return claimed
    }

    /// - Parameter id: only this one. `nil` for whichever is there.
    func clearIncomingChipPayload(id: UUID? = nil) {
        guard ((try? incomingChipFile.load { $0 != nil }) ?? nil) == true else { return }
        _ = try? incomingChipFile.update(default: nil) { if id == nil || $0?.id == id { $0 = nil } }
    }

    /// Convenience alias used by Camera Scan and Photo Viewer: writes to the shared
    /// `KeyboardIncoming/payload.json` store so Yap Keyboard offers it immediately.
    @discardableResult
    func offerIncomingChip(_ payload: YapIncomingChipPayload, now: Date? = nil) -> Bool {
        (try? offerToKeyboard(payload, now: now ?? payload.createdAt)) == true
    }

    /// Convenience alias for `loadIncomingChipPayload(now:)`.
    func incomingChip(now: Date = Date()) -> YapIncomingChipPayload? {
        loadIncomingChipPayload(now: now)
    }

    /// Convenience alias for `clearIncomingChipPayload(id:)`.
    func clearIncomingChip(id: UUID? = nil) {
        clearIncomingChipPayload(id: id)
    }
}
