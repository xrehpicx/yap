import Foundation

// What keeps Yap Keyboard from changing text it has no business changing: Undo only ever
// removes what the keyboard itself just inserted, and a dictation that finished while the
// keyboard was away is only inserted where it was asked for. Pure logic, so it can be tested
// without a text field.

// MARK: - Undo

/// The text Yap Keyboard inserted, newest last, so Undo can take exactly that back out.
///
/// Remembering how many characters went in is not enough. By the time Undo is pressed the
/// cursor may have moved, the text may have been edited, or a different field may have
/// focus, and deleting "the last 40 characters" there would eat someone's words. So the
/// stack keeps the inserted text itself and checks it against what is in front of the
/// cursor before anything is deleted.
public struct YapKeyboardUndoStack: Equatable, Sendable {
    public static let limit = 20
    /// When the app only shows part of the text before the cursor, at least this much of it
    /// has to match the end of the insertion.
    public static let minimumPartialMatch = 8

    public private(set) var entries: [String] = []

    public init() {}

    public var canUndo: Bool {
        !entries.isEmpty
    }

    public mutating func record(_ inserted: String) {
        guard !inserted.isEmpty else { return }
        entries.append(inserted)
        if entries.count > Self.limit {
            entries.removeFirst(entries.count - Self.limit)
        }
    }

    public mutating func removeAll() {
        entries.removeAll()
    }

    /// Whether the newest insertion is still right in front of the cursor.
    public func isValid(contextBeforeInput: String?) -> Bool {
        guard let newest = entries.last else { return false }
        return Self.deleteCount(forInserted: newest, contextBeforeInput: contextBeforeInput) != nil
    }

    /// Forgets everything once the text in front of the cursor is no longer what the
    /// keyboard put there: the cursor moved, something was edited, or the field changed.
    /// Returns whether Undo is still on offer.
    @discardableResult
    public mutating func validate(contextBeforeInput: String?) -> Bool {
        guard canUndo else { return false }
        guard isValid(contextBeforeInput: contextBeforeInput) else {
            entries.removeAll()
            return false
        }
        return true
    }

    /// Takes the newest insertion off the stack and returns how many times to delete
    /// backward. Returns `nil`, and forgets everything, when that would no longer remove
    /// exactly what was inserted.
    public mutating func popForUndo(contextBeforeInput: String?) -> Int? {
        guard let newest = entries.last,
              let count = Self.deleteCount(forInserted: newest, contextBeforeInput: contextBeforeInput) else {
            entries.removeAll()
            return nil
        }
        entries.removeLast()
        return count
    }

    /// How many backward deletes remove `inserted`, or `nil` when the text before the cursor
    /// does not end with it.
    ///
    /// Apps do not always hand a keyboard everything before the cursor: a long dictation can
    /// reach further back than `documentContextBeforeInput` does. Then all of what is
    /// visible has to be the tail of the insertion.
    public static func deleteCount(forInserted inserted: String, contextBeforeInput: String?) -> Int? {
        guard !inserted.isEmpty, let context = contextBeforeInput, !context.isEmpty else { return nil }
        if context.hasSuffix(inserted) {
            return inserted.count
        }
        if context.count < inserted.count,
           context.count >= min(minimumPartialMatch, inserted.count),
           inserted.hasSuffix(context) {
            return inserted.count
        }
        return nil
    }
}

// MARK: - Where A Dictation Belongs

/// What kind of field the cursor is in, as far as a keyboard can tell: the traits the app
/// set on it. A message field, a search field and a URL bar differ in these even when all
/// three are empty.
///
/// Raw values of `UIKeyboardType`, `UIReturnKeyType` and `UITextAutocapitalizationType`,
/// kept as numbers so this file needs no UIKit.
public struct YapTextTraitsFingerprint: Codable, Equatable, Hashable, Sendable {
    public var keyboardType: Int
    public var returnKeyType: Int
    public var autocapitalizationType: Int
    /// Whether text may go in there at all. `nil` in what an older build saved.
    public var sensitivity: YapFieldSensitivity?
    /// `UITextContentType.rawValue`: of two fields on one page it may be all that differs. `nil`
    /// for a field that names none.
    public var contentType: String?

    public init(
        keyboardType: Int, returnKeyType: Int, autocapitalizationType: Int, sensitivity: YapFieldSensitivity? = nil,
        contentType: String? = nil
    ) {
        self.keyboardType = keyboardType
        self.returnKeyType = returnKeyType
        self.autocapitalizationType = autocapitalizationType
        self.sensitivity = sensitivity
        self.contentType = contentType
    }
}

/// Which document, and where in it, Yap Keyboard was asked to dictate into.
///
/// The text before the cursor is kept as a hash only: enough to tell "the same place" from
/// "somewhere else" later, without storing what was written there.
public struct YapDocumentAnchor: Codable, Equatable, Sendable {
    /// How much of the text before the cursor goes into the fingerprint.
    public static let fingerprintLength = 64
    /// A fingerprint of fewer characters than this proves nothing: two empty message fields
    /// look the same.
    public static let minimumEvidenceLength = 12

    /// `UITextDocumentProxy.documentIdentifier`; a different field has a different one.
    public var documentID: String?
    /// Hash of the last `fingerprintLength` characters before the cursor.
    public var contextHash: String?
    /// How many characters went into `contextHash`.
    public var contextLength: Int
    public var anchoredAt: TimeInterval
    /// The field's text input traits. `nil` for an anchor saved by a build that did not
    /// record them.
    public var traits: YapTextTraitsFingerprint?

    public init(
        documentID: UUID?,
        contextBeforeInput: String?,
        traits: YapTextTraitsFingerprint? = nil,
        at date: Date = Date()
    ) {
        self.documentID = documentID?.uuidString
        let tail = String((contextBeforeInput ?? "").suffix(Self.fingerprintLength))
        self.contextLength = tail.count
        self.contextHash = tail.isEmpty ? nil : Self.hash(tail)
        self.anchoredAt = date.timeIntervalSince1970
        self.traits = traits
    }

    /// FNV-1a, 64-bit: stable between the keyboard's process launches, unlike `Hasher`.
    static func hash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    /// An anchor that does not say is no better than a field that did not.
    public var sensitivity: YapFieldSensitivity { traits?.sensitivity ?? .unknown }

    /// The same document, as far as iOS says.
    public func isSameDocument(as other: YapDocumentAnchor) -> Bool {
        guard let documentID, let otherID = other.documentID else { return false }
        return documentID == otherID
    }

    /// The same text in front of the cursor, and enough of it to mean something.
    public func hasSameContext(as other: YapDocumentAnchor) -> Bool {
        guard let contextHash, let otherHash = other.contextHash else { return false }
        return contextLength >= Self.minimumEvidenceLength
            && contextLength == other.contextLength
            && contextHash == otherHash
    }

    /// The text in front of the cursor is exactly what it was, however little of it there
    /// is. Two empty fields count: on its own this proves nothing, which is why it is only
    /// ever used together with the traits and the timing of a wake.
    public func hasIdenticalContext(as other: YapDocumentAnchor) -> Bool {
        contextLength == other.contextLength && contextHash == other.contextHash
    }

    /// The cursor is in another field now: iOS says that it is another document, or the field
    /// says that it is of another kind. A web page may have one document for all of its fields.
    /// What is not known on either side is no sign of it.
    public func isAnotherField(than other: YapDocumentAnchor) -> Bool {
        if let documentID, let otherID = other.documentID, documentID != otherID { return true }
        if let traits, let otherTraits = other.traits, traits != otherTraits { return true }
        return false
    }

    /// Both fields are of the same kind, and both said so.
    public func hasSameTraits(as other: YapDocumentAnchor) -> Bool {
        guard let traits, let otherTraits = other.traits else { return false }
        return traits == otherTraits
    }
}

public enum YapPendingDeliveryDecision: Equatable, Sendable {
    /// The cursor is where the dictation was asked for: insert it.
    case insert
    /// It might not be. Show "Dictation ready" with Insert and Discard.
    case askFirst(Reason)

    public enum Reason: String, Sendable {
        /// The text has been waiting for the keyboard for too long.
        case stale
        /// iOS says this is a different field.
        case documentChanged
        /// Nothing says it is the same field.
        case unverifiable
        /// It very likely is, on the way back from Yap, where iOS gives the same field a new
        /// identifier. Another app's empty field looks just the same, so it is offered.
        case likelySameField
        /// It is, or was asked for in, a field for a password, a code or an identifier, or one
        /// that did not say what it is. Nothing goes in there, asked or not.
        case restrictedField
    }

    /// The text goes in without asking.
    public var insertsWithoutAsking: Bool {
        self == .insert
    }
}

/// The trip to Yap and back that a dictation started from a cold keyboard goes through.
public struct YapWakeReturn: Codable, Equatable, Sendable {
    /// When Yap Keyboard opened Yap.
    public var wokeAt: TimeInterval
    /// How many times the keyboard has appeared since. The first is the way back.
    public var appearances: Int

    public init(wokeAt: Date = Date(), appearances: Int = 0) {
        self.wokeAt = wokeAt.timeIntervalSince1970
        self.appearances = appearances
    }

    public var isFirstAppearance: Bool {
        appearances == 1
    }
}

/// Decides what happens to a finished dictation when Yap Keyboard is on screen to take it.
///
/// A dictation started in one field must never land in another one: a reply dictated for one
/// chat, inserted into a different one, is the worst thing this keyboard could do. So text
/// is only inserted by itself when it is certain that the cursor is where it was asked for.
/// Once the keyboard has been away only iOS can say so, by naming the same document.
public enum YapPendingDeliveryLogic {
    /// Text that has been ready for longer than this is never inserted without asking.
    public static let maximumResultAge: TimeInterval = 60
    /// A wake older than this no longer vouches for the field the keyboard comes back to.
    public static let maximumWakeAge: TimeInterval = 90

    /// - Parameters:
    ///   - anchor: where the dictation was asked for. Finishing it somewhere else does not move
    ///     it. `nil` when that is not known, or the cursor has been in another field since.
    ///   - current: where the cursor is now.
    ///   - completedAt: when Yap finished the text.
    ///   - wake: set when the dictation was started by opening Yap from a cold keyboard.
    ///   - isUninterrupted: this keyboard has been on screen since it was asked for. One that was
    ///     away may be in another app now.
    public static func decide(
        anchor: YapDocumentAnchor?,
        current: YapDocumentAnchor,
        completedAt: Date,
        wake: YapWakeReturn? = nil,
        isUninterrupted: Bool = false,
        now: Date = Date()
    ) -> YapPendingDeliveryDecision {
        // Before anything else: a password field may be the very one the cursor was in, once its
        // contents are hidden again.
        guard current.sensitivity == .ordinary else { return .askFirst(.restrictedField) }
        guard let anchor else { return .askFirst(.unverifiable) }
        // One that does not say, as an older build's does not, is no better than a password's.
        guard anchor.sensitivity == .ordinary else { return .askFirst(.restrictedField) }
        // One document may hold several fields, and the same words may be in front of the cursor
        // in two of them.
        guard anchor.hasSameTraits(as: current) else { return .askFirst(.documentChanged) }
        if now.timeIntervalSince(completedAt) > maximumResultAge {
            return .askFirst(.stale)
        }
        if anchor.isSameDocument(as: current) {
            // A page has one document for all of its fields.
            return isUninterrupted || anchor.hasIdenticalContext(as: current) ? .insert : .askFirst(.unverifiable)
        }
        // iOS does not name one of the two. The same text in front of the cursor is the evidence
        // that is left, and it counts only where the keyboard has not been away: the same draft
        // may be in another app.
        guard anchor.documentID != nil, current.documentID != nil else {
            return isUninterrupted && anchor.hasSameContext(as: current) ? .insert : .askFirst(.unverifiable)
        }
        if let wake, isSoftVerified(anchor: anchor, current: current, wake: wake, now: now) {
            return .askFirst(.likelySameField)
        }
        return .askFirst(.documentChanged)
    }

    /// What was missing when `decide` said `.askFirst(.unverifiable)`, for the log: which of the
    /// two fields is not known, and whether the text before the cursor could have told.
    public static func unverifiableBranch(anchor: YapDocumentAnchor?, current: YapDocumentAnchor?) -> String {
        guard let current else { return "no_current" }
        guard let anchor else { return "no_anchor" }
        let unnamed: String
        switch (anchor.documentID == nil, current.documentID == nil) {
        case (true, true): unnamed = "both_unnamed"
        case (true, false): unnamed = "anchor_unnamed"
        case (false, true): unnamed = "current_unnamed"
        case (false, false): unnamed = "named"
        }
        let hasEvidence = anchor.contextLength >= YapDocumentAnchor.minimumEvidenceLength
        return "\(unnamed)_\(hasEvidence ? "context_differs" : "context_short")"
    }

    /// Coming back from waking Yap, iOS hands the field the user left a new identifier, so
    /// "the same document" can never be shown. All four of these together say that it very
    /// likely is. That is no proof, so the text waits behind Insert all the same:
    ///
    /// 1. the text in front of the cursor is what it was (empty to empty counts),
    /// 2. the field's traits are what they were,
    /// 3. this is the first time the keyboard has appeared since the wake, and
    /// 4. the wake was no more than `maximumWakeAge` ago.
    public static func isSoftVerified(
        anchor: YapDocumentAnchor,
        current: YapDocumentAnchor,
        wake: YapWakeReturn,
        now: Date = Date()
    ) -> Bool {
        let wakeAge = now.timeIntervalSince1970 - wake.wokeAt
        return anchor.hasIdenticalContext(as: current)
            && anchor.hasSameTraits(as: current)
            && wake.isFirstAppearance
            && wakeAge >= 0
            && wakeAge <= maximumWakeAge
    }
}

// MARK: - Action Button Straight Into Yap Keyboard

/// Written by Yap Keyboard for as long as it is on screen, so Yap knows there is a cursor
/// it can type at right now. This is what lets an Action Button dictation land in the app
/// in front, with no app switch and no microphone kept open.
public struct YapActiveKeyboardPresence: Codable, Equatable, Sendable {
    /// How often the keyboard stamps it.
    public static let heartbeatInterval: TimeInterval = 1.5
    /// Older than this and the keyboard is gone, or its app was suspended.
    public static let freshness: TimeInterval = 4

    public var isVisible: Bool
    public var updatedAt: TimeInterval
    /// The field the keyboard is typing into.
    public var anchor: YapDocumentAnchor?

    public init(isVisible: Bool, updatedAt: Date = Date(), anchor: YapDocumentAnchor? = nil) {
        self.isVisible = isVisible
        self.updatedAt = updatedAt.timeIntervalSince1970
        self.anchor = anchor
    }

    /// The keyboard is on screen now, in a field it can name and may type into.
    public func canReceive(now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince1970 - updatedAt
        // A stamp from the future means a clock change; do not trust it.
        return isVisible && age >= -1 && age < Self.freshness
            && anchor?.documentID != nil && anchor?.sensitivity == .ordinary
    }
}

/// One finished Action Button dictation, handed to Yap Keyboard to type at the cursor.
public struct YapKeyboardDirectDelivery: Codable, Equatable, Sendable {
    /// The dictation's id in history.
    public var id: UUID
    public var text: String
    public var createdAt: TimeInterval
    /// The field Yap saw the keyboard in when it decided to send the text this way.
    public var documentID: String?
    public var source: YapDictationSource

    public init(
        id: UUID,
        text: String,
        createdAt: Date = Date(),
        documentID: String?,
        source: YapDictationSource = .actionButton
    ) {
        self.id = id
        self.text = text
        self.createdAt = createdAt.timeIntervalSince1970
        self.documentID = documentID
        self.source = source
    }
}

/// Yap Keyboard's answer to a `YapKeyboardDirectDelivery`.
public struct YapKeyboardDeliveryAck: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        /// Typed at the cursor.
        case inserted
        /// The cursor had moved to another field: it is waiting behind Insert and Discard.
        case pending
        case ignored
    }

    public var id: UUID
    public var outcome: Outcome
    public var at: TimeInterval

    public init(id: UUID, outcome: Outcome, at: Date = Date()) {
        self.id = id
        self.outcome = outcome
        self.at = at.timeIntervalSince1970
    }
}

/// Both ends of sending an Action Button dictation straight to Yap Keyboard.
public enum YapKeyboardDirectInsert {
    /// A delivery the keyboard has not picked up after this long is no longer wanted.
    public static let deliveryLifetime: TimeInterval = 5
    /// How long Yap waits to hear that the keyboard typed the text before it goes on to
    /// the Mac instead.
    public static let ackTimeout: TimeInterval = 0.9

    public enum Route: Equatable, Sendable {
        /// Yap Keyboard is up: hand it the text.
        case keyboard(documentID: String)
        /// It is not. Clipboard, history and the Mac, as before.
        case standard
    }

    /// Yap's side: where a finished Action Button dictation goes.
    public static func route(presence: YapActiveKeyboardPresence?, now: Date = Date()) -> Route {
        guard let presence, presence.canReceive(now: now), let documentID = presence.anchor?.documentID else {
            return .standard
        }
        return .keyboard(documentID: documentID)
    }

    public enum Acceptance: Equatable, Sendable {
        /// Type it at the cursor.
        case insert
        /// The cursor is in another field now: offer it with Insert and Discard.
        case askFirst
        /// Not for this keyboard, already handled, or too old.
        case ignore
    }

    /// The keyboard's side: what to do with a delivery it has just been told about.
    ///
    /// - Parameters:
    ///   - isOnScreen: the keyboard has finished appearing and knows its text field.
    ///   - handled: the id of the last delivery this keyboard dealt with.
    public static func accept(
        _ delivery: YapKeyboardDirectDelivery,
        current: YapDocumentAnchor,
        isOnScreen: Bool,
        handled: UUID?,
        now: Date = Date()
    ) -> Acceptance {
        guard isOnScreen, delivery.source == .actionButton, delivery.id != handled else { return .ignore }
        // Yap then does with it what it does when no keyboard is up.
        guard current.sensitivity == .ordinary else { return .ignore }
        guard !delivery.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .ignore }
        let age = now.timeIntervalSince1970 - delivery.createdAt
        guard age >= -1, age <= deliveryLifetime else { return .ignore }
        guard let wanted = delivery.documentID, let here = current.documentID else { return .askFirst }
        return wanted == here ? .insert : .askFirst
    }

    /// Yap's side again: whether the keyboard's answer means the text is in.
    public static func isInserted(_ ack: YapKeyboardDeliveryAck?, for id: UUID) -> Bool {
        ack?.id == id && ack?.outcome == .inserted
    }

    /// The keyboard has the text, one way or the other, so it is not sent to the Mac too.
    public static func isHandled(_ ack: YapKeyboardDeliveryAck?, for id: UUID) -> Bool {
        guard let ack, ack.id == id else { return false }
        return ack.outcome == .inserted || ack.outcome == .pending
    }
}

/// Whether Yap is taking an Action Button dictation right now, for the Yap Dictate control
/// in Control Center and on the Lock Screen.
public struct YapDictationActivityState: Codable, Equatable, Sendable {
    /// A flag that has not been written for this long was left by a crash. Yap writes it
    /// again every minute for as long as a dictation is recording or paused
    /// (`YapControlActivityPublisher`), so one that is still going never gets this old,
    /// however long its pauses make it.
    public static let lifetime: TimeInterval = 11 * 60

    public var isDictating: Bool
    public var updatedAt: TimeInterval

    public init(isDictating: Bool, updatedAt: Date = Date()) {
        self.isDictating = isDictating
        self.updatedAt = updatedAt.timeIntervalSince1970
    }

    public func isActive(now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince1970 - updatedAt
        return isDictating && age >= -1 && age < Self.lifetime
    }
}

// MARK: - Setup

/// Written by Yap Keyboard each time it appears, so Yap can tell whether setup is done.
/// The keyboard can only write to the shared container with Full Access, so in practice
/// this exists only once Full Access has been allowed.
public struct YapKeyboardSetupStatus: Codable, Equatable, Sendable {
    public var hasFullAccess: Bool
    public var lastSeenAt: TimeInterval

    public init(hasFullAccess: Bool, lastSeenAt: Date = Date()) {
        self.hasFullAccess = hasFullAccess
        self.lastSeenAt = lastSeenAt.timeIntervalSince1970
    }
}

public enum YapKeyboardSetupState: Equatable, Sendable {
    /// Yap Keyboard is not in the list of keyboards.
    case notAdded
    /// It is in the list, but has not been seen with Full Access.
    case needsFullAccess
    case ready

    public var isReady: Bool {
        self == .ready
    }
}

public enum YapKeyboardSetupLogic {
    /// - Parameters:
    ///   - isEnabledInSettings: whether Yap Keyboard is among the keyboards switched on in
    ///     Settings; `nil` when iOS does not say.
    ///   - status: what the keyboard last reported.
    public static func state(isEnabledInSettings: Bool?, status: YapKeyboardSetupStatus?) -> YapKeyboardSetupState {
        // Removed again after it was set up.
        if isEnabledInSettings == false {
            return .notAdded
        }
        if status?.hasFullAccess == true {
            return .ready
        }
        return (isEnabledInSettings == true || status != nil) ? .needsFullAccess : .notAdded
    }
}

// MARK: - "Away From This Wi-Fi" Field

/// What to do with the text in Mac Sync's extra host field as it is being edited.
public enum YapExtraHostDraft {
    public enum Resolution: Equatable, Sendable {
        case save(host: String, port: Int)
        /// The field was emptied on purpose.
        case clear
        /// Half-typed or not an address: leave what is saved alone.
        case keep
    }

    /// - Parameter isFinal: the field was submitted or left. Only then does an empty field
    ///   clear the saved host; while typing, an empty field is just someone starting over.
    public static func resolve(
        draft: String,
        savedHost: String,
        savedPort: Int,
        isFinal: Bool
    ) -> Resolution {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return (isFinal && !savedHost.isEmpty) ? .clear : .keep
        }
        guard let endpoint = YapSyncEndpoint.parse(trimmed) else { return .keep }
        // Parsed with a different default, a port that was typed stays the same.
        let hasExplicitPort = YapSyncEndpoint.parse(trimmed, defaultPort: 1)?.port == endpoint.port
        let port: Int
        if hasExplicitPort {
            port = endpoint.port
        } else if endpoint.name == savedHost {
            // The same host again, shown without its port: keep the custom port it has.
            port = savedPort
        } else {
            port = YapPeerSyncConstants.defaultPort
        }
        if endpoint.name == savedHost, port == savedPort {
            return .keep
        }
        return .save(host: endpoint.name, port: port)
    }

    /// What the field shows for a saved host: the port too, when it is not the usual one.
    public static func display(host: String, port: Int) -> String {
        guard !host.isEmpty else { return "" }
        guard port != YapPeerSyncConstants.defaultPort else { return host }
        return host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }
}
