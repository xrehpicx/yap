import Foundation

/// What the app in front showed of its field, the last time it was asked.
public struct YapHostLook: Equatable, Sendable, YapRedactedDebugOutput {
    public enum Selection: Sendable {
        case unknown
        case none
        case some
    }

    /// The text before the cursor, as far as the app shows it.
    public var before: String
    /// There is something after the cursor. `false` as well where nobody asked: it is only asked
    /// where nothing is before it.
    public var hasTextAfter: Bool
    public var hasText: Bool
    public var selection: Selection
    /// As `YapSafeDocumentIdentifier` has it: `nil` where the app has none.
    public var documentID: String?

    public init(
        before: String, hasTextAfter: Bool = false, hasText: Bool, selection: Selection = .none, documentID: String?
    ) {
        self.before = before
        self.hasTextAfter = hasTextAfter
        self.hasText = hasText
        self.selection = selection
        self.documentID = documentID
    }

    /// There is nothing in the field at all.
    public var isBlank: Bool { before.isEmpty && !hasTextAfter && !hasText && selection != .some }
    var isAllSelected: Bool { selection == .some && before.isEmpty && !hasTextAfter }

    public var redactedSummary: String {
        "YapHostLook(\(before.count) before, has text: \(hasText), \(selection))"
    }
}

/// A message that left the field.
public struct YapSentMessage: Equatable, Sendable, YapRedactedDebugOutput {
    /// `nil` where it is not certain that every word of it came from this keyboard.
    public var text: String?
    public var documentID: String
    /// When the field was first seen empty.
    public var sentAt: TimeInterval
    /// The next message is being written already.
    public var isWritingOn: Bool

    public init(text: String?, documentID: String, sentAt: TimeInterval, isWritingOn: Bool = false) {
        self.text = text
        self.documentID = documentID
        self.sentAt = sentAt
        self.isWritingOn = isWritingOn
    }

    public var redactedSummary: String { "YapSentMessage(known: \(text != nil), writing on: \(isWritingOn))" }
}

/// Tells a message that was sent from one that was deleted, and from a cursor that went to
/// another field.
///
/// A keyboard is not told that something was sent. All it can see is that the app emptied the
/// field by itself, so that is what is looked for: text that was put in from here, and that the
/// app has shown, is gone all at once from the same document, stays gone for `settleSeconds`, and
/// nobody deleted, cut or selected it. An app's own "clear" button looks the same, which is why
/// one send alone teaches `YapFollowUpEngine` nothing.
///
/// Whatever is not certain counts as not sent. With no document identifier, or another one than
/// before, there is no telling fields apart, and nothing is ever taken for sent.
///
/// It holds the text of one message, in memory. `forget()` lets go of it.
public struct YapMessageSendDetector: Sendable, YapRedactedDebugOutput {
    /// For this long after an edit an app may still show the text from before, and a field that
    /// reads as empty may not be.
    public static let settleSeconds: TimeInterval = 0.35
    /// A field that is empty this soon after a Delete may have been emptied by it.
    public static let deleteVetoSeconds: TimeInterval = 1
    /// A longer message is still seen to be sent. What it said is not known then.
    public static let maximumDraftLength = 280
    /// An app that shows only the end of a text shows at least this much of it.
    private static let minimumWindow = 64
    /// Two readings of the clock may subtract to a hair less.
    private static let clockTolerance: TimeInterval = 1e-6

    public enum Phase: Equatable, Sendable {
        case idle
        case drafting
        /// The field reads as empty, and is not believed yet.
        case settling
    }

    private struct Draft {
        var text = ""
        /// All that is in the field came from here, in this order.
        var isWhole: Bool
        var documentID: String?
        var lastEditAt: TimeInterval
        var lastDeleteAt = -TimeInterval.infinity
        var sendKeyAt = -TimeInterval.infinity
        /// Return put a new line in, and the app has not shown any text since.
        var awaitsTextAfterNewline = false
        /// Words that may still change: a dictation as it is heard.
        var marked: String?
        /// What the app showed before the cursor last.
        var shown: String?
        /// How much of `text`, from its start, the app has been seen to have.
        var confirmed = 0
        var emptySince: TimeInterval?
        /// What went in since the field reads as empty.
        var typedSince = ""

        var isBlank: Bool { (text + (marked ?? "")).allSatisfy(\.isWhitespace) }
    }

    private var draft: Draft?
    private var lastLook: YapHostLook?
    private var latestAt: TimeInterval = 0

    public init() {}

    public var phase: Phase {
        guard let draft else { return .idle }
        return draft.emptySince == nil ? .drafting : .settling
    }

    /// When to look at the field again: it reads as empty, or never showed what went in, and not
    /// every app calls back. `nil` when there is nothing to wait for.
    public var recheckAt: TimeInterval? {
        guard let draft else { return nil }
        if let emptySince = draft.emptySince { return max(emptySince, draft.lastEditAt) + Self.settleSeconds }
        return draft.shown == nil ? draft.lastEditAt + Self.settleSeconds : nil
    }

    /// Another field, another document, or nothing may be known of this one.
    public mutating func forget() {
        draft = nil
        lastLook = nil
        latestAt = 0
    }

    // MARK: - What the keyboard does

    /// - Parameter isUsersOwn: typed or said by the user, and not pasted.
    public mutating func inserted(_ text: String, isUsersOwn: Bool = true, at time: TimeInterval) {
        guard !text.isEmpty, advance(to: time) else { return }
        var draft = draftForEdit(at: time)
        draft.marked = nil
        // There is text again, and no Delete from before it can have emptied the field.
        draft.lastDeleteAt = -.infinity
        draft.awaitsTextAfterNewline = text.last?.isNewline == true
        put(text, in: &draft)
        if !isUsersOwn { draft.isWhole = false }
        draft.lastEditAt = time
        self.draft = draft
    }

    /// Return in a field that says "Send" on it. The app empties the field, or it does not: this
    /// only means that a Delete just before was not what did.
    public mutating func sendKeyPressed(at time: TimeInterval) {
        guard advance(to: time), var draft else { return }
        draft.sendKeyAt = time
        draft.lastEditAt = time
        self.draft = draft
    }

    /// One Delete: a character, or whatever was selected.
    public mutating func deleted(at time: TimeInterval) {
        guard advance(to: time) else { return }
        guard var draft else { return }
        draft.lastEditAt = time
        draft.lastDeleteAt = time
        if draft.emptySince != nil {
            // There was nothing there to delete but what was just typed.
            guard draft.typedSince.popLast() != nil else { return self.draft = nil }
        } else if lastLook?.selection == .some {
            if lastLook?.isAllSelected == true { return self.draft = nil }
            draft.isWhole = false
            lastLook?.selection = .none
        } else if draft.marked != nil {
            draft.isWhole = false
        } else {
            _ = draft.text.popLast()
            draft.confirmed = min(draft.confirmed, draft.text.count)
        }
        guard draft.text.isEmpty, draft.emptySince == nil, draft.marked == nil else { return self.draft = draft }
        // The user took all of it out: there is nothing left to send. A word that is put right goes
        // out like this too, and what comes in its place begins where it did.
        if draft.isWhole, let documentID = draft.documentID {
            lastLook = YapHostLook(before: "", hasText: false, documentID: documentID)
        }
        self.draft = nil
    }

    /// The cursor was moved from here. What is typed next is not at the end.
    public mutating func cursorMoved(at time: TimeInterval) {
        guard advance(to: time), draft != nil else { return }
        draft?.isWhole = false
        draft?.lastEditAt = time
    }

    /// Words that may still change stand at the cursor, in the place of the last ones.
    public mutating func marked(_ text: String, at time: TimeInterval) {
        guard advance(to: time) else { return }
        guard !text.isEmpty || draft != nil else { return }
        var draft = draftForEdit(at: time)
        draft.marked = text
        draft.lastEditAt = time
        self.draft = draft
    }

    /// They are final, or were taken out again.
    public mutating func unmarked(at time: TimeInterval) {
        guard advance(to: time), var draft, let marked = draft.marked else { return }
        draft.marked = nil
        put(marked, in: &draft)
        draft.lastEditAt = time
        self.draft = draft.isBlank && draft.typedSince.isEmpty ? nil : draft
    }

    // MARK: - What the app shows

    /// The app was looked at. Call it again at `recheckAt`.
    ///
    /// - Returns: the message, once, when it is certain that one was sent.
    public mutating func looked(_ look: YapHostLook, at time: TimeInterval) -> YapSentMessage? {
        guard advance(to: time) else { return nil }
        let wasAllSelected = lastLook?.isAllSelected == true
        var look = look
        // Not asked this time: what was known of it still holds.
        if look.selection == .unknown, let known = lastLook?.selection { look.selection = known }
        defer { lastLook = look }
        guard var draft else { return nil }
        guard let documentID = draft.documentID, documentID == look.documentID else {
            self.draft = nil
            return nil
        }
        guard look.isBlank else {
            return showsText(look, in: draft, documentID: documentID, at: time)
        }
        // Not shown yet: the app is behind, and was empty before.
        guard draft.shown != nil else { return nil }
        guard draft.marked == nil, !wasAllSelected, !draft.awaitsTextAfterNewline || draft.sendKeyAt > draft.lastDeleteAt,
              draft.sendKeyAt > draft.lastDeleteAt || (draft.emptySince ?? time) - draft.lastDeleteAt >= Self.deleteVetoSeconds
        else {
            self.draft = nil
            return nil
        }
        let emptySince = draft.emptySince ?? time
        draft.emptySince = emptySince
        self.draft = draft
        guard time - max(emptySince, draft.lastEditAt) >= Self.settleSeconds - Self.clockTolerance else { return nil }
        return send(draft, documentID: documentID, at: emptySince, nowIs: time)
    }

    /// There is text in the field: the draft, the next message, or something else.
    private mutating func showsText(
        _ look: YapHostLook, in shown: Draft, documentID: String, at time: TimeInterval
    ) -> YapSentMessage? {
        var draft = shown
        if let emptySince = draft.emptySince {
            // Only what was typed since is there: the rest was sent, and the next one begun.
            if !draft.typedSince.isEmpty, look.before == draft.typedSince, !draft.text.hasSuffix(draft.typedSince) {
                return send(draft, documentID: documentID, at: emptySince, nowIs: time, look: look)
            }
            // The app was behind, or put it back. It is still the same message.
            draft.text += draft.typedSince
            draft.typedSince = ""
            draft.emptySince = nil
        }
        draft.shown = look.before
        if Self.isShown(draft.text, as: look.before) { draft.confirmed = draft.text.count }
        draft.awaitsTextAfterNewline = false
        self.draft = draft
        return nil
    }

    // MARK: - Internals

    private mutating func send(
        _ draft: Draft, documentID: String, at emptySince: TimeInterval, nowIs time: TimeInterval, look: YapHostLook? = nil
    ) -> YapSentMessage {
        var next: Draft?
        if !draft.typedSince.isEmpty {
            next = Draft(text: draft.typedSince, isWhole: true, documentID: documentID, lastEditAt: draft.lastEditAt)
            next?.shown = look?.before
        }
        self.draft = next
        return YapSentMessage(
            text: Self.text(of: draft), documentID: documentID, sentAt: emptySince, isWritingOn: next != nil
        )
    }

    /// What was sent, where the app showed the same thing as is known here.
    private static func text(of draft: Draft) -> String? {
        guard draft.isWhole, let shown = draft.shown, draft.text.count <= maximumDraftLength else { return nil }
        // Looked at right after a key, it may have shown the text from before that. Less than it had
        // already shown means that the cursor was put into the middle of it.
        let isBehind = !shown.isEmpty && shown.count >= draft.confirmed && draft.text.hasPrefix(shown)
        guard isShown(draft.text, as: shown) || isBehind else { return nil }
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// An app may show only the line the cursor is on, or the end of a long text.
    private static func isShown(_ text: String, as shown: String) -> Bool {
        if text == shown { return true }
        guard !shown.isEmpty, text.hasSuffix(shown) else { return false }
        return shown.count >= minimumWindow || text.dropLast(shown.count).last?.isNewline == true
    }

    private func draftForEdit(at time: TimeInterval) -> Draft {
        guard let draft else {
            // Only a field that was empty holds nothing but what goes in from here.
            let startsBlank = lastLook.map { $0.isBlank || $0.isAllSelected } ?? false
            return Draft(isWhole: startsBlank, documentID: lastLook?.documentID, lastEditAt: time)
        }
        return draft
    }

    private mutating func put(_ text: String, in draft: inout Draft) {
        if lastLook?.selection == .some {
            // Typed over what was selected.
            if lastLook?.isAllSelected == true {
                draft.text = ""
                draft.isWhole = true
            } else {
                draft.isWhole = false
            }
            lastLook?.selection = .none
        }
        if draft.emptySince != nil {
            draft.typedSince += text
        } else if draft.text.count <= Self.maximumDraftLength {
            draft.text += text
        }
    }

    /// `false` for a time that cannot be. A clock that went back says nothing of what is known.
    private mutating func advance(to time: TimeInterval) -> Bool {
        guard YapPolishClock.isValid(time, after: latestAt) else {
            if YapPolishClock.isValid(time) { forget() }
            return false
        }
        latestAt = time
        return true
    }

    public var redactedSummary: String { "YapMessageSendDetector(\(phase))" }
}
