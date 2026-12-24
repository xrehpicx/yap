import Foundation

// Scratchpad Drafts. A draft is a note like any other, in the same file and behind the same Privacy
// Lock, that also says how far along it is. There is no second store: `YapNotesStore` has them all.

/// How far along a Scratchpad draft is.
public struct YapNoteDraft: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        /// Not used yet.
        case open
        /// Typed into a field at least once. It stays: one draft may go to three chats.
        case pasted
        /// Finished with. It is off the keyboard, and in Yap for `lifetime`.
        case done
    }

    /// How long one that is done can still be brought back.
    public static let lifetime: TimeInterval = 7 * 24 * 3_600

    public var state: State
    /// Since when, in whole milliseconds, as the times of a note are.
    public var changedAtMillis: Int64

    public init(_ state: State = .open, changedAtMillis: Int64 = YapNote.now()) {
        self.state = state
        self.changedAtMillis = changedAtMillis
    }
}

extension YapNote {
    /// Done, and its time is up. One from the future is kept: the clock was set back.
    public func isExpiredDraft(now: Int64 = YapNote.now()) -> Bool {
        guard let draft, draft.state == .done else { return false }
        return YapDraftAge.millis(since: draft.changedAtMillis, now: now) >= Int64(YapNoteDraft.lifetime * 1_000)
    }

    /// A draft the keyboard still offers.
    public var isDraftInHand: Bool { draft.map { $0.state != .done } ?? false }

    /// Of what is new in a draft, nothing has been pasted yet: it is open again. A note that is no
    /// draft stays none, and one with nothing on it begins as one.
    ///
    /// What begins a draft is kept to the letter, empty lines and all. It is a message, and not a
    /// list that something is added to.
    public func drafting(_ text: String, now: Int64 = YapNote.now()) -> YapNote? {
        guard isBlank else {
            guard var next = adding(text, now: now) else { return nil }
            if draft != nil { next.draft = YapNoteDraft(.open, changedAtMillis: now) }
            return next
        }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return nil }
        var next = self
        next.text = words
        next.marks = []
        next.isTitled = false
        next.draft = YapNoteDraft(.open, changedAtMillis: now)
        next.updatedAtMillis = now
        return next
    }

    /// A draft that has come this far. `nil` for a note that is none, or not any more.
    public func marked(_ state: YapNoteDraft.State, now: Int64 = YapNote.now()) -> YapNote? {
        guard let draft, draft.state != state else { return nil }
        var next = self
        next.draft = YapNoteDraft(state, changedAtMillis: now)
        return next
    }
}

/// How old a draft is, in as few letters as a row on the keyboard has room for.
public enum YapDraftAge {
    public static func text(for draft: YapNoteDraft, updatedAtMillis: Int64, now: Int64 = YapNote.now()) -> String {
        guard draft.state == .pasted else { return short(since: updatedAtMillis, now: now) }
        let age = short(since: draft.changedAtMillis, now: now)
        return age == "now" ? "Pasted" : "Pasted \(age) ago"
    }

    /// The times come from a file, and one that is damaged may say anything. 0 for the future.
    static func millis(since then: Int64, now: Int64) -> Int64 {
        guard now >= then else { return 0 }
        let (age, isTooLong) = now.subtractingReportingOverflow(then)
        return isTooLong ? .max : age
    }

    static func short(since then: Int64, now: Int64) -> String {
        let minutes = millis(since: then, now: now) / 60_000
        switch minutes {
        case 0: return "now"
        case 1..<60: return "\(minutes)m"
        case 60..<(24 * 60): return "\(minutes / 60)h"
        default: return "\(minutes / (24 * 60))d"
        }
    }
}
