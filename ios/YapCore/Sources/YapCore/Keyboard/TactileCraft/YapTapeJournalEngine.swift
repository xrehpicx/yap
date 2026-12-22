import Foundation

// Tape: a ribbon that winds the text back and forward again, from one checkpoint to the
// next. The journal remembers what the keyboard itself changed, in memory only, for the one
// field it is in. It hands out an edit only when the text in front of the cursor is still
// what the journal left there.

// MARK: - What Goes In

/// The field as it is right now.
public struct YapTapeField: Equatable, Sendable {
    /// `UITextDocumentProxy.documentIdentifier`. `nil` when the host names no document: then
    /// there is nothing to key a journal by, and none is kept.
    public var documentIdentifier: String?
    /// A field nothing may be remembered from: `YapKeyboardPrivacyPolicy.isRestricted`.
    public var isSensitive: Bool
    /// The text before the cursor with every change so far in it: `YapTextShadowEngine`'s,
    /// where the host is a moment behind. A context that lags reads as a changed text.
    public var contextBeforeInput: String?
    /// Text is selected. Deleting would take the selection, so no edit is handed out.
    public var hasSelection: Bool

    public init(
        documentIdentifier: String?,
        isSensitive: Bool = false,
        contextBeforeInput: String?,
        hasSelection: Bool = false
    ) {
        self.documentIdentifier = documentIdentifier
        self.isSensitive = isSensitive
        self.contextBeforeInput = contextBeforeInput
        self.hasSelection = hasSelection
    }
}

/// What a checkpoint was made by.
public enum YapTapeCheckpointKind: String, CaseIterable, Sendable {
    case sentence
    case dictation
    case paste
    case swipeBurst
    case stretch
    /// What was typed since the last checkpoint, when the ribbon is taken hold of.
    case typing

    public var label: String {
        switch self {
        case .sentence: return "Sentence"
        case .dictation: return "Dictation"
        case .paste: return "Paste"
        case .swipeBurst: return "Swipe"
        case .stretch: return "Stretch"
        case .typing: return "Typing"
        }
    }
}

/// A place on the tape: the text as it was after one change.
public struct YapTapeCheckpoint: Equatable, Identifiable, Sendable {
    /// Counts up through a journal and is never used twice in it.
    public let id: Int
    public let kind: YapTapeCheckpointKind
    /// The end of the text before the cursor at this checkpoint: at most 64 characters and
    /// 256 UTF-8 bytes. Empty when the last character is larger than that by itself.
    public let tailContext: String
    /// What the change put in.
    public let deltaText: String
    /// What the change took out, right before where `deltaText` went in.
    public let removedText: String

    public var label: String { kind.label }
}

// MARK: - What Comes Out

/// Moves the text from one checkpoint to another. The opposite move is its exact reverse.
public struct YapTapeStepEdit: Equatable, Sendable {
    /// `deleteBackward()` this many times, then insert `insertText`.
    public var deleteBackwardCount: Int
    public var insertText: String
    /// The index the journal is at once this is done.
    public var targetIndex: Int
}

public enum YapTapeStepResult: Equatable, Sendable {
    /// The text was checked: do this now. The journal counts it as done.
    case edit(YapTapeStepEdit)
    /// Already there, or nothing to go to.
    case unchanged
    /// The text before the cursor is not what the journal left there. Nothing may be
    /// touched, and the journal stays where it is.
    case hostDiverged
}

/// Where the finger is on the ribbon.
public struct YapTapeScrubTarget: Equatable, Sendable {
    /// From 0, before the oldest checkpoint, to the number of checkpoints.
    public var index: Int
    /// The checkpoint at `index`. `nil` at 0.
    public var checkpoint: YapTapeCheckpoint?
    /// Detents passed since the last call: one tick each.
    public var detentTicks: Int
}

// MARK: - Journal

/// The operation journal behind the ribbon and the Undo and Redo buttons.
///
/// How the keyboard uses it:
/// - `sync` when the keyboard appears and whenever the field may have changed.
/// - `noteTyping` for each key, which reads nothing from the host.
/// - `record` right after a sentence ends, or a dictation, a paste, a swipe or a stretch.
/// - `beginScrub`, `scrub(dx:)` and `move(to:in:)` for the ribbon; `undo` and `redo` for the
///   buttons.
///
/// An `.edit` is applied as it is and not noted or recorded: the journal knows of it.
///
/// The whole of what is to be deleted has to be visible in the context. A host that shows
/// less, as some do after a very long dictation, reads as diverged.
public struct YapTapeJournalEngine: Sendable {
    public static let maximumCheckpoints = 40
    /// UTF-8 bytes of text kept in all, so a few huge pastes do not fill the extension's
    /// memory: the changes in the checkpoints and typed since, and the text each is told by.
    /// The oldest checkpoints go first.
    public static let maximumRetainedBytes = 400_000
    /// How many checkpoints back from the newest the Undo button goes.
    public static let buttonStepLimit = 5
    public static let detentPoints = 24.0
    private static let slack = 0.15

    public private(set) var documentIdentifier: String?
    /// Where the text is: this many checkpoints are in it, and the rest can be redone.
    public private(set) var currentIndex = 0

    private var entries: [Entry] = []
    /// Bytes in `entries`. Every change to them goes with one to this.
    private var entryBytes = 0
    /// The text before the oldest checkpoint. `nil` when no journal is kept.
    private var base: Tail?
    /// Typed since the checkpoint at `currentIndex`.
    private var pending = Edit()
    private var nextID = 1
    private var scrubbing: Scrub?

    private struct Scrub: Sendable {
        var origin: Int
        var target: Int
    }

    private struct Entry: Sendable {
        var id: Int
        var kind: YapTapeCheckpointKind
        var edit: Edit
        var tail: Tail

        var byteCount: Int { edit.byteCount + tail.byteCount }

        var checkpoint: YapTapeCheckpoint {
            YapTapeCheckpoint(
                id: id, kind: kind, tailContext: tail.text, deltaText: edit.inserted, removedText: edit.removed
            )
        }
    }

    public init() {}

    public var checkpoints: [YapTapeCheckpoint] { entries.map(\.checkpoint) }

    public var canUndo: Bool {
        !pending.isEmpty || currentIndex > max(0, entries.count - Self.buttonStepLimit)
    }

    public var canRedo: Bool { currentIndex < entries.count }

    public mutating func reset() {
        self = YapTapeJournalEngine()
    }

    // MARK: Recording

    /// Follows the field. Everything is forgotten when the document is another one, has no
    /// identifier, or is sensitive.
    ///
    /// - Returns: whether a journal is kept here.
    @discardableResult
    public mutating func sync(_ field: YapTapeField) -> Bool {
        guard follow(field) else { return false }
        // After a drop the journal may not know what is left. With nothing to undo or redo
        // yet, it can take the field's word for it, but not for there being nothing.
        if entries.isEmpty, pending.isEmpty, let known = base, known.isUnknown,
           let context = field.contextBeforeInput, !context.isEmpty {
            base = known.seeing(context)
        }
        return true
    }

    private mutating func follow(_ field: YapTapeField) -> Bool {
        guard let identifier = field.documentIdentifier, !field.isSensitive else {
            reset()
            return false
        }
        if identifier != documentIdentifier {
            reset()
            documentIdentifier = identifier
        }
        if base == nil {
            base = Tail(reported: field.contextBeforeInput ?? "")
        }
        return true
    }

    /// The user typed or deleted. What had been undone can no longer be redone.
    ///
    /// When what was typed is over `maximumRetainedBytes` by itself, it can no longer be
    /// undone, and the journal goes on from the text as it is now.
    public mutating func noteTyping(deleted: String = "", inserted: String) {
        addToPending(Edit(removed: deleted, inserted: inserted))
        keepWithinLimits()
    }

    private mutating func addToPending(_ edit: Edit) {
        guard base != nil, !edit.isEmpty else { return }
        scrubbing = nil
        if canRedo {
            entryBytes -= entries[currentIndex...].reduce(0) { $0 + $1.byteCount }
            entries.removeSubrange(currentIndex...)
        }
        if !pending.append(edit) {
            // What was deleted is not what was there: the cursor moved. Begin at the next record.
            startOver(from: nil)
        }
    }

    /// Makes a checkpoint of a change. Call it right after the change, with the field as it
    /// is then.
    ///
    /// A sentence takes in everything typed since the last checkpoint. Before any other
    /// change, what was typed becomes a checkpoint of its own, so undoing a dictation leaves
    /// the words typed ahead of it. Swipes in a row share one.
    ///
    /// If the text no longer follows from the last checkpoint, the journal starts over with
    /// this change as its first.
    ///
    /// - Returns: the checkpoint, or `nil` when none was made: in a sensitive field, when
    ///   nothing changed, when the change is not to be seen before the cursor, and when it
    ///   alone is over `maximumRetainedBytes`.
    @discardableResult
    public mutating func record(
        _ kind: YapTapeCheckpointKind, deleted: String = "", inserted: String = "", in field: YapTapeField
    ) -> YapTapeCheckpoint? {
        let own = Edit(removed: deleted, inserted: inserted)
        let isFirstSight = base == nil || documentIdentifier != field.documentIdentifier
        // Not `sync`: the field has this change in it already.
        guard follow(field) else { return nil }
        if isFirstSight { return startOver(with: own, kind, in: field) }

        if kind != .sentence, kind != .typing, !own.isEmpty, !pending.isEmpty,
           let typed = tail(at: currentIndex)?.applying(pending) {
            // Checked below, together with the change that follows it.
            _ = seal(.typing, tail: typed)
        }
        // Sealed below once it is checked against the field, and held to the limits there.
        addToPending(own)
        guard base != nil else { return startOver(with: own, kind, in: field) }
        guard !pending.isEmpty else { return nil }
        guard let tail = tailAfterPending(in: field) else { return startOver(with: own, kind, in: field) }
        learnTails(from: field)
        return seal(kind, tail: tail)
    }

    /// Whether typing `inserted` after `context` ends a sentence: white space after a full
    /// stop, with or without a closing quote between them, or a new line after some text.
    public static func endsSentence(typing inserted: String, after context: String) -> Bool {
        guard let typed = inserted.last, typed.isWhitespace else { return false }
        var before = Substring(context + inserted.dropLast())
        guard let last = before.last, !last.isWhitespace else { return false }
        if typed.isNewline { return true }
        while let last = before.last, YapTextClass.closingDelimiters.contains(last) { before.removeLast() }
        return before.last.map(YapTextClass.sentenceTerminators.contains) ?? false
    }

    private mutating func seal(_ kind: YapTapeCheckpointKind, tail: Tail) -> YapTapeCheckpoint? {
        let edit = pending
        pending = Edit()
        guard edit.removed != edit.inserted else {
            keepWithinLimits()
            return nil
        }

        var entry = Entry(id: nextID, kind: kind, edit: edit, tail: tail)
        if kind == .swipeBurst, let last = entries.last, last.kind == .swipeBurst {
            var joined = last.edit
            if joined.append(edit) {
                entry.id = last.id
                entry.edit = joined
                entryBytes -= last.byteCount
                entries.removeLast()
            }
        }
        if entry.id == nextID { nextID += 1 }
        entries.append(entry)
        entryBytes += entry.byteCount
        currentIndex = entries.count
        keepWithinLimits()
        return entries.last?.checkpoint
    }

    /// What `maximumRetainedBytes` limits.
    var retainedBytes: Int { entryBytes + pending.byteCount + (base?.byteCount ?? 0) }

    /// Lets go of the oldest checkpoints, and of what is pending only when it is too much by
    /// itself. The text is where it was, so the journal's place in it moves with them.
    private mutating func keepWithinLimits() {
        while let oldest = entries.first,
              entries.count > Self.maximumCheckpoints || retainedBytes > Self.maximumRetainedBytes {
            entryBytes -= oldest.byteCount
            entries.removeFirst()
            base = oldest.tail
            currentIndex -= 1
        }
        if retainedBytes > Self.maximumRetainedBytes {
            startOver(from: base?.applying(pending))
        }
    }

    private mutating func startOver(from tail: Tail?) {
        entries.removeAll()
        entryBytes = 0
        currentIndex = 0
        pending = Edit()
        scrubbing = nil
        base = tail
    }

    /// Only a change that can be seen before the cursor begins a journal. A deletion leaves
    /// nothing there to tell its place by.
    private mutating func startOver(
        with edit: Edit, _ kind: YapTapeCheckpointKind, in field: YapTapeField
    ) -> YapTapeCheckpoint? {
        let context = field.contextBeforeInput ?? ""
        guard !edit.inserted.isEmpty, context.hasSuffix(edit.inserted) else {
            startOver(from: Tail(reported: context))
            return nil
        }
        startOver(from: Tail(reported: context.dropLast(edit.inserted.count) + edit.removed))
        pending = edit
        return seal(kind, tail: Tail(reported: context))
    }

    /// The tail once `pending` is in the text, or `nil` when the context shows otherwise.
    private func tailAfterPending(in field: YapTapeField) -> Tail? {
        guard let expected = tail(at: currentIndex)?.applying(pending) else { return nil }
        let context = field.contextBeforeInput ?? ""
        // More was deleted than the host had ever shown, and now it shows nothing: all of it.
        if expected.text.isEmpty, expected.hidden == nil, !expected.isUnreadable, context.isEmpty {
            return Tail(reported: context)
        }
        guard expected.isBeforeCursor(in: context), YapTextClass.ends(context, with: pending.inserted) else {
            return nil
        }
        return context.count > expected.text.count ? expected.seeing(context) : expected
    }

    /// Deleting further back than a tail reaches leaves one with little or nothing in it, and
    /// the way back to it could not be checked. Once the field is seen to have `pending` in
    /// it, taking the changes out again shows what was there. Call it right before `seal`.
    ///
    /// Every tail is looked at: a full one can have a short one before it. When the field
    /// shows no more than the changes, nothing is learned. That is not an empty field.
    private mutating func learnTails(from field: YapTapeField) {
        guard let oldest = (0...currentIndex).first(where: { tail(at: $0)?.isShort == true }) else { return }
        var text = field.contextBeforeInput ?? ""
        var edit = pending
        var index = currentIndex
        while let known = tail(at: index), YapTextClass.ends(text, with: edit.inserted) {
            text = String(text.dropLast(edit.inserted.count)) + edit.removed
            let seen = known.seeing(text)
            guard known.agrees(with: seen) else { return }
            if known.isShort, seen.text.count > known.text.count { setTail(seen, at: index) }
            guard index > oldest else { return }
            index -= 1
            edit = entries[index].edit
        }
    }

    private mutating func setTail(_ tail: Tail, at index: Int) {
        guard index > 0 else {
            base = tail
            return
        }
        entryBytes += tail.byteCount - entries[index - 1].tail.byteCount
        entries[index - 1].tail = tail
    }

    private func tail(at index: Int) -> Tail? {
        index == 0 ? base : entries[index - 1].tail
    }

    // MARK: The Ribbon

    /// The finger is on the ribbon. What was typed since the last checkpoint becomes one, so
    /// winding back does not lose it.
    ///
    /// - Returns: `false` when there is nothing to wind to.
    public mutating func beginScrub(in field: YapTapeField) -> Bool {
        scrubbing = nil
        guard sync(field), sealTyping(in: field), !entries.isEmpty else { return false }
        scrubbing = Scrub(origin: currentIndex, target: currentIndex)
        return true
    }

    /// - Parameter dx: points from where the drag began. Left is back, right is forward.
    public mutating func scrub(dx: Double) -> YapTapeScrubTarget {
        guard let scrub = scrubbing else { return target(currentIndex, ticks: 0) }
        let detent = YapDragDetents.detent(
            translation: dx, step: Self.detentPoints, slack: Self.slack, current: scrub.target - scrub.origin
        )
        let index = min(max(scrub.origin + detent, 0), entries.count)
        scrubbing?.target = index
        return target(index, ticks: abs(index - scrub.target))
    }

    public mutating func endScrub() {
        scrubbing = nil
    }

    private func target(_ index: Int, ticks: Int) -> YapTapeScrubTarget {
        YapTapeScrubTarget(
            index: index, checkpoint: index == 0 ? nil : entries[index - 1].checkpoint, detentTicks: ticks
        )
    }

    // MARK: Moving

    /// The edit that takes the text to a checkpoint, however many there are between.
    public mutating func move(to index: Int, in field: YapTapeField) -> YapTapeStepResult {
        guard field.documentIdentifier == documentIdentifier, sync(field) else {
            sync(field)
            return .unchanged
        }
        guard sealTyping(in: field) else { return .hostDiverged }
        let target = min(max(index, 0), entries.count)
        guard target != currentIndex else { return .unchanged }

        let steps = target < currentIndex
            ? entries[target..<currentIndex].reversed().map(\.edit.reversed)
            : entries[currentIndex..<target].map(\.edit)
        var whole = Edit()
        let isJoined = steps.allSatisfy { whole.append($0) }

        let context = field.contextBeforeInput ?? ""
        guard isJoined, !field.hasSelection,
              tail(at: currentIndex)?.isBeforeCursor(in: context) == true,
              YapTextClass.ends(context, with: whole.removed) else { return .hostDiverged }

        currentIndex = target
        // Only what differs is touched: fixing one letter does not retype the sentence.
        let least = YapTailDiff.edit(from: whole.removed, to: whole.inserted)
        return .edit(YapTapeStepEdit(
            deleteBackwardCount: least.removed.count, insertText: least.inserted, targetIndex: target
        ))
    }

    /// One checkpoint back, at most `buttonStepLimit` from the newest.
    public mutating func undo(in field: YapTapeField) -> YapTapeStepResult {
        guard field.documentIdentifier == documentIdentifier, sync(field) else {
            sync(field)
            return .unchanged
        }
        guard sealTyping(in: field) else { return .hostDiverged }
        return canUndo ? move(to: currentIndex - 1, in: field) : .unchanged
    }

    /// One checkpoint forward.
    public mutating func redo(in field: YapTapeField) -> YapTapeStepResult {
        move(to: currentIndex + 1, in: field)
    }

    /// `false` when the text is not what was typed. The journal then starts over from here:
    /// what is pending has no place in the text any more.
    private mutating func sealTyping(in field: YapTapeField) -> Bool {
        guard !pending.isEmpty else { return true }
        guard !field.hasSelection else { return false }
        guard let tail = tailAfterPending(in: field) else {
            startOver(from: Tail(reported: field.contextBeforeInput ?? ""))
            return false
        }
        learnTails(from: field)
        _ = seal(.typing, tail: tail)
        return true
    }
}

// MARK: - Pieces

private extension YapTapeJournalEngine {
    /// `removed` was before the cursor and `inserted` is there instead.
    struct Edit: Equatable, Sendable {
        private(set) var removed: String
        private(set) var inserted: String
        /// Kept up to date rather than counted: text from the host can be slow to count.
        private(set) var byteCount: Int

        init(removed: String = "", inserted: String = "") {
            self.removed = removed
            self.inserted = inserted
            byteCount = removed.utf8.count + inserted.utf8.count
        }

        var isEmpty: Bool { removed.isEmpty && inserted.isEmpty }
        var reversed: Edit { Edit(removed: inserted, inserted: removed) }

        /// Makes the two one. `false`, with nothing changed, when `next` removes something
        /// this one did not leave there.
        ///
        /// This runs on every key, so typing adds to the text in place.
        mutating func append(_ next: Edit) -> Bool {
            if YapTextClass.ends(inserted, with: next.removed) {
                if !next.removed.isEmpty {
                    let end = inserted.index(inserted.endIndex, offsetBy: -next.removed.count)
                    byteCount -= inserted[end...].utf8.count
                    inserted.removeSubrange(end...)
                }
                inserted += next.inserted
                byteCount += next.inserted.utf8.count
                return true
            }
            if YapTextClass.ends(next.removed, with: inserted) {
                self = Edit(
                    removed: String(next.removed.dropLast(inserted.count)) + removed, inserted: next.inserted
                )
                return true
            }
            return false
        }
    }

    /// The last of the text before the cursor, as evidence that it is still the same text.
    struct Tail: Equatable, Sendable {
        static let limit = 64
        /// One character can carry any number of combining marks, so characters alone bound
        /// nothing.
        static let byteLimit = 256
        /// A host may show less than the tail, but not less than this.
        static let minimumEvidence = 8

        let text: String
        /// How many characters are before `text`, as far as the host showed. `nil` when more
        /// was deleted than it had shown: then there may be any number.
        let hidden: Int?
        /// The last character is over `byteLimit` by itself, so it is not kept.
        let isUnreadable: Bool

        /// There is nothing before `text`.
        var isWhole: Bool { hidden == 0 }
        /// There is text to tell the place by, but none of it is known.
        var isUnknown: Bool { text.isEmpty && !isWhole }
        /// Seeing the field again may show more of the text.
        var isShort: Bool { !isWhole && !isUnreadable && text.count < Self.limit }
        var byteCount: Int { text.utf8.count }

        /// Keeps whole characters from the end, up to both limits.
        init(text: String, hidden: Int?) {
            var start = text.endIndex
            var characters = 0
            var bytes = 0
            while start > text.startIndex, characters < Self.limit {
                let previous = text.index(before: start)
                bytes += text[previous..<start].utf8.count
                guard bytes <= Self.byteLimit else { break }
                characters += 1
                start = previous
            }
            self.text = String(text[start...])
            self.hidden = hidden.map { $0 + text[..<start].count }
            isUnreadable = characters == 0 && !text.isEmpty
        }

        init(reported context: String) {
            self.init(text: context, hidden: 0)
        }

        func applying(_ edit: Edit) -> Tail? {
            if YapTextClass.ends(text, with: edit.removed) {
                // Nothing was changed, or nothing that is kept.
                if edit.isEmpty { return self }
                return Tail(text: String(text.dropLast(edit.removed.count)) + edit.inserted, hidden: hidden)
            }
            // More was deleted than the tail remembers.
            guard !isWhole, YapTextClass.ends(edit.removed, with: text) else { return nil }
            let further = edit.removed.count - text.count
            return Tail(text: edit.inserted, hidden: hidden.flatMap { $0 >= further ? $0 - further : nil })
        }

        /// The same place, with the text the host shows there. The count stays: a host that
        /// shows less does not mean there is less.
        func seeing(_ context: String) -> Tail {
            let shown = context.count
            let known = hidden.map { $0 + text.count }
            return Tail(text: context, hidden: known.flatMap { $0 >= shown ? $0 - shown : nil })
        }

        /// Whether both can be the end of one text, of which one may show more.
        func agrees(with other: Tail) -> Bool {
            if isUnreadable || other.isUnreadable { return text.isEmpty && other.text.isEmpty }
            return YapTextClass.ends(text, with: other.text) || YapTextClass.ends(other.text, with: text)
        }

        func isBeforeCursor(in context: String) -> Bool {
            // Not knowing the text is not the same as knowing there is none.
            guard !text.isEmpty else { return isWhole && context.isEmpty }
            if context.count > text.count {
                return !isWhole && context.hasSuffix(text)
            }
            return context.count >= min(Self.minimumEvidence, text.count) && YapTextClass.ends(text, with: context)
        }
    }
}
