import Foundation

// "Continue draft from Mac": a chip in the keyboard's top strip that types a draft begun on the
// paired Mac. Here is when there is one and what it says. Drawing it and getting the draft from
// the Mac are the keyboard's and the app's side.

/// The kind of app the draft was written in. One that is not known here is `other`.
public enum YapMacDraftCategory: String, Codable, CaseIterable, Sendable {
    case message, email, notes, document, code, browser, other
    /// Nothing written in one is ever offered.
    case passwordManager

    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
    }
}

/// A draft as the Mac hands it over.
public struct YapMacDraft: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var id: UUID
    public var text: String
    /// When it was last changed on the Mac.
    public var updatedAt: Date
    public var category: YapMacDraftCategory
    public var sourceDeviceID: String

    public init(id: UUID, text: String, updatedAt: Date, category: YapMacDraftCategory, sourceDeviceID: String) {
        self.id = id
        self.text = text
        self.updatedAt = updatedAt
        self.category = category
        self.sourceDeviceID = sourceDeviceID
    }

    /// Never the words, so that none of them ends up in a log.
    public var description: String { "YapMacDraft(\(category.rawValue), \(text.utf8.count) bytes)" }
    public var debugDescription: String { description }
}

/// What the chip shows. The draft itself is only given out by `insert`.
public struct YapContinueFromMacChip: Equatable, Sendable, Identifiable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let category: YapMacDraftCategory
    /// The first few words. `nil` when there is an address, a number or a link in the draft:
    /// then only its length is shown.
    public let snippet: String?
    public let characterCount: Int
    public let expiresAt: Date
    /// Another one for every text that is taken in. Two versions of a draft can look the same
    /// here, and a tap must insert the one that was shown. It is random and not made from the
    /// text, which could be guessed from a hash.
    let version: UUID

    public var description: String { "YapContinueFromMacChip(\(category.rawValue), \(characterCount) characters)" }
    public var debugDescription: String { description }
}

/// Where the cursor is and what is locked, asked for every time. What is not known is `nil`, and
/// then there is no chip.
public struct YapContinueFromMacContext: Equatable, Sendable {
    public var isPrivacyLocked: Bool?
    public var isVaultLocked: Bool?
    public var field: YapTextFieldTraits?
    /// The Macs this iPhone is paired with now.
    public var pairedMacIDs: Set<String>

    public init(isPrivacyLocked: Bool?, isVaultLocked: Bool?, field: YapTextFieldTraits?, pairedMacIDs: Set<String>) {
        self.isPrivacyLocked = isPrivacyLocked
        self.isVaultLocked = isVaultLocked
        self.field = field
        self.pairedMacIDs = pairedMacIDs
    }

    var isLocked: Bool { isPrivacyLocked != false || isVaultLocked != false }

    /// Not a password, code, number, card, link or address field: the ones nothing is learned from.
    var takesProse: Bool {
        guard let field else { return false }
        return !field.isSecureTextEntry && field.policy.allowsLearning
    }
}

/// The drafts that were inserted or dismissed. Kept by the keyboard between launches, so that a
/// draft the Mac sends again does not come back. It holds identifiers and nothing written.
public struct YapHandledMacDrafts: Codable, Equatable, Sendable {
    static let maximumCount = 64
    private(set) var ids: [UUID] = []

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ids = Array(try c.decode([UUID].self, forKey: .ids).suffix(Self.maximumCount))
    }

    func contains(_ id: UUID) -> Bool { ids.contains(id) }

    mutating func insert(_ id: UUID) {
        guard !contains(id) else { return }
        ids.append(id)
        if ids.count > Self.maximumCount { ids.removeFirst(ids.count - Self.maximumCount) }
    }

    /// Takes in what another keyboard process handled, its ids as the older ones.
    mutating func merge(_ other: YapHandledMacDrafts) {
        ids = Array((other.ids.filter { !ids.contains($0) } + ids).suffix(Self.maximumCount))
    }
}

public struct YapContinueFromMacChipEngine: Sendable {
    public enum Refusal: Equatable, Sendable {
        case locked, unpaired, stale, handled, empty, tooLong, secret
        /// The one that is waiting is newer.
        case outdated
    }

    public static let freshness: TimeInterval = 5 * 60
    /// How far ahead of this iPhone the Mac's clock may be.
    static let clockLead: TimeInterval = 30
    /// Longer drafts are not offered: they are not read, and could not be checked.
    public static let maximumBytes = 16 * 1_024
    static let snippetLength = 32

    private struct Waiting: Sendable {
        var draft: YapMacDraft
        var receivedAt: Date
        var chip: YapContinueFromMacChip
    }

    private var waiting: Waiting?
    private let freshness: TimeInterval
    /// Save this after `insert` and `dismiss`.
    public private(set) var handled: YapHandledMacDrafts

    /// - Parameter freshness: how long a draft is offered, `Self.freshness` at most.
    public init(handled: YapHandledMacDrafts = YapHandledMacDrafts(), freshness: TimeInterval = Self.freshness) {
        self.handled = handled
        self.freshness = freshness.isFinite ? min(max(0, freshness), Self.freshness) : 0
    }

    // MARK: A draft arrives

    /// Takes in a draft, in place of the one that was waiting. `nil` when it was taken; one that
    /// is refused is not kept.
    @discardableResult
    public mutating func receive(_ draft: YapMacDraft, in context: YapContinueFromMacContext, now: Date) -> Refusal? {
        update(in: context, now: now)
        guard !context.isLocked else { return .locked }
        guard context.pairedMacIDs.contains(draft.sourceDeviceID) else { return .unpaired }
        guard !handled.contains(draft.id) else { return .handled }
        let age = now.timeIntervalSince(draft.updatedAt)
        guard age.isFinite, age >= -Self.clockLead, age < freshness else { return .stale }
        if let waiting, waiting.draft.updatedAt > draft.updatedAt { return .outdated }
        // The Mac sent the same again: the chip on screen stays good. By the bytes, because to
        // Swift two spellings of "é" are equal.
        if let waiting, waiting.draft == draft, waiting.draft.text.utf8.elementsEqual(draft.text.utf8) { return nil }

        // From here on an older version of the same draft must not be offered either.
        if waiting?.draft.id == draft.id { waiting = nil }
        guard !YapEditLearnSensitivity.isTooLong(draft.text, limit: Self.maximumBytes) else { return .tooLong }
        guard draft.text.contains(where: { $0.isLetter || $0.isNumber }) else { return .empty }
        let found = YapEditLearnSensitivity.scan(draft.text)
        guard draft.category != .passwordManager, found.isDisjoint(with: .blocking),
              !Self.hasControlCharacters(draft.text), !YapClipSecretScanner.findsSecret(in: draft.text) else {
            return .secret
        }
        waiting = Waiting(
            draft: draft, receivedAt: now,
            chip: YapContinueFromMacChip(
                id: draft.id, category: draft.category, snippet: Self.snippet(of: draft.text, found: found),
                characterCount: draft.text.count,
                // A clock that is ahead does not make it last longer.
                expiresAt: min(draft.updatedAt, now).addingTimeInterval(freshness),
                version: UUID()
            )
        )
        return nil
    }

    /// No text field makes one, and they can hide what is typed.
    private static func hasControlCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            $0.properties.generalCategory == .control && $0 != "\n" && $0 != "\r" && $0 != "\t"
        }
    }

    static func snippet(of text: String, found: YapEditLearnSensitivity) -> String? {
        guard found.isDisjoint(with: [.emailAddress, .phoneNumber, .link]) else { return nil }
        // Enough for the snippet in any script, so a long draft is not gone over again.
        let start = String(text.prefix(4 * snippetLength))
        // Marks that turn the direction of the text around could make the chip say another thing.
        let visible = String(String.UnicodeScalarView(start.unicodeScalars.filter { !$0.properties.isBidiControl }))
        let line = visible.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard line.count > snippetLength || start.count < text.count else { return line }
        let cut = line.prefix(snippetLength)
        let end = cut.count == line.count ? nil : cut.lastIndex(of: " ")
        let whole = end.map { cut[..<$0] } ?? cut
        return whole.trimmingCharacters(in: .whitespaces) + "…"
    }

    // MARK: The chip

    /// The chip to show in this field now, `nil` for none. Drops a draft that is too old, comes
    /// from a Mac that is no longer paired, or was waiting when something was locked. In a field
    /// that is only the wrong one it keeps waiting.
    public mutating func chip(in context: YapContinueFromMacContext, now: Date) -> YapContinueFromMacChip? {
        update(in: context, now: now)
        return context.takesProse ? waiting?.chip : nil
    }

    /// When to ask again without anything else having happened.
    public var expiresAt: Date? { waiting?.chip.expiresAt }

    /// The chip was tapped. Gives the text to insert, once.
    public mutating func insert(
        _ chip: YapContinueFromMacChip, in context: YapContinueFromMacContext, now: Date
    ) -> String? {
        // The very version that is shown: the draft may have changed under the finger.
        guard self.chip(in: context, now: now) == chip, let text = waiting?.draft.text else { return nil }
        handled.insert(chip.id)
        waiting = nil
        return text
    }

    public mutating func dismiss(_ chip: YapContinueFromMacChip) {
        handled.insert(chip.id)
        if waiting?.draft.id == chip.id { waiting = nil }
    }

    /// Lets go of the draft that is waiting. It may be received again.
    mutating func dropWaiting() { waiting = nil }

    /// What was saved of the drafts handled before, once it has been read.
    mutating func adopt(handled saved: YapHandledMacDrafts) {
        handled.merge(saved)
        if let waiting, handled.contains(waiting.draft.id) { self.waiting = nil }
    }

    private mutating func update(in context: YapContinueFromMacContext, now: Date) {
        guard let waiting else { return }
        let isFresh = now < waiting.chip.expiresAt
            // The clock was set back: how old it is can no longer be told.
            && now >= waiting.receivedAt.addingTimeInterval(-Self.clockLead)
        if context.isLocked || !isFresh || !context.pairedMacIDs.contains(waiting.draft.sourceDeviceID) {
            self.waiting = nil
        }
    }
}
