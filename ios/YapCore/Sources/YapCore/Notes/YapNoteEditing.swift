import Foundation

/// What is selected in a note, or where the cursor is.
public struct YapNoteSelection: Equatable, Sendable {
    public var start: Int
    public var end: Int

    public init(_ start: Int, _ end: Int) {
        self.start = min(start, end)
        self.end = max(start, end)
    }

    public init(_ cursor: Int) { self.init(cursor, cursor) }

    public var isCursor: Bool { start == end }
}

extension YapNoteEdit {
    /// The one edit that makes `new` out of `old`: `proposed` where that is what happened, or
    /// else what is different between the two.
    ///
    /// - Parameter cursor: where the cursor is now. One of two equal letters was typed, and the
    ///   texts alone do not say which.
    public static func between(
        _ old: some YapNoteCharacters, _ new: some YapNoteCharacters, proposed: YapNoteEdit? = nil, cursor: Int? = nil
    ) -> YapNoteEdit? {
        let old = old.noteUnits, new = new.noteUnits
        guard old != new else { return nil }
        if let proposed, proposed.start >= 0, proposed.end <= old.count, proposed.start <= proposed.end,
           old[..<proposed.start] + Array(proposed.text.utf16) + old[proposed.end...] == new[...] {
            return proposed
        }
        let shorter = min(old.count, new.count)
        // What is behind the cursor was not typed just now.
        let most = cursor.map { min(shorter, max(new.count - $0, 0)) } ?? shorter
        var tail = 0
        while tail < most, old[old.count - 1 - tail] == new[new.count - 1 - tail] { tail += 1 }
        var head = 0
        while head < shorter - tail, old[head] == new[head] { head += 1 }
        // Never through the middle of an emoji.
        if head > 0, UTF16.isLeadSurrogate(new[head - 1]) { head -= 1 }
        if tail > 0, UTF16.isTrailSurrogate(new[new.count - tail]) { tail -= 1 }
        return YapNoteEdit(head, old.count - tail, YapNoteText.string(new[head..<(new.count - tail)]))
    }

    /// This edit where `other` was made first, to the same text. What was typed is never lost, and
    /// neither is what `other` put there: it takes the place of what is left of the words it was
    /// typed over, or goes behind what is there instead of them. `nil` when there is nothing left
    /// of it, as when it took away words that are gone.
    func rebased(over other: YapNoteShift) -> YapNoteEdit? {
        if start >= other.end { return YapNoteEdit(start + other.change, end + other.change, text) }
        if end <= other.start { return self }
        let behind = other.start + other.length
        // Words went from the middle of those typed over, and nothing came instead.
        if start < other.start, other.end < end, other.length == 0 { return YapNoteEdit(start, end + other.change, text) }
        if other.start <= start, other.end < end { return YapNoteEdit(behind, end + other.change, text) }
        if start < other.start, end <= other.end { return YapNoteEdit(start, other.start, text) }
        return text.isEmpty ? nil : YapNoteEdit(behind, behind, text)
    }
}

/// Where an edit was made and how much it put there, without the words.
struct YapNoteShift: Equatable, Sendable {
    var start: Int
    var end: Int
    var length: Int
    /// The edit this one took back, by its place in the log.
    var undone: Int?

    init(_ start: Int, _ end: Int, length: Int, undone: Int? = nil) {
        self.start = start
        self.end = end
        self.length = length
        self.undone = undone
    }

    init(_ edit: YapNoteEdit) { self.init(edit.start, edit.end, length: edit.length) }

    var change: Int { length - (end - start) }
}

/// Every edit made to the text of a note since it was opened, in order. Two texts do not say
/// which of two equal words is the new one. This does.
struct YapNoteLog: Sendable {
    /// Of the one opening of a note it belongs to.
    private(set) var id = UUID()
    /// The oldest are forgotten once there are twice as many.
    static let most = 4_096
    private var shifts: [YapNoteShift] = []
    private var forgotten = 0

    var count: Int { forgotten + shifts.count }

    mutating func add(_ shift: YapNoteShift) {
        shifts.append(shift)
        guard shifts.count > Self.most * 2 else { return }
        shifts.removeFirst(Self.most)
        forgotten += Self.most
    }

    /// The edits from `place` on that still count, with their places in the log: one that was
    /// taken back, and what took it back, are both left out. `nil` when they are forgotten.
    private func standing(from place: Int) -> [(place: Int, shift: YapNoteShift)]? {
        guard place >= forgotten, place <= count else { return nil }
        var standing: [(place: Int, shift: YapNoteShift)] = []
        for index in place..<count {
            let shift = shifts[index - forgotten]
            if let undone = shift.undone, standing.last?.place == undone {
                standing.removeLast()
            } else {
                standing.append((index, shift))
            }
        }
        return standing
    }

    func since(_ place: Int) -> [YapNoteShift]? { standing(from: place)?.map(\.shift) }

    /// Takes back everything from `place` on, the last first. Returns `false`, with nothing
    /// logged, when that is forgotten.
    mutating func takeBack(to place: Int) -> Bool {
        guard let standing = standing(from: place) else { return false }
        for (index, shift) in standing.reversed() {
            add(YapNoteShift(shift.start, shift.start + shift.length, length: shift.end - shift.start, undone: index))
        }
        return true
    }
}

/// What a text view has on screen of a note. It can be behind: nothing may be changed there
/// while an input method is at it, and the note goes on all the same, spoken into or changed by a
/// button. What was typed is typed into what was on screen, so it is found by comparing with
/// that, and then moved along with every edit made to the note since.
public struct YapNoteOnScreen: Sendable {
    public let id: UUID
    public private(set) var units: [UInt16]
    public private(set) var selection: YapNoteSelection
    /// The log it was shown from, and how much of it is on screen.
    private let log: UUID
    private let seen: Int
    /// What happened to the note since, in order.
    private var missed: [YapNoteShift] = []

    public init(_ editing: YapNoteEditing) {
        id = editing.id
        units = editing.units
        selection = editing.selection
        log = editing.log.id
        seen = editing.log.count
    }

    /// Something happened to the note that is not on screen.
    public var isBehind: Bool { !missed.isEmpty }

    /// The note is `editing` now. It is not on screen until `show`.
    public mutating func follow(_ editing: YapNoteEditing) {
        if editing.log.id == log, let since = editing.log.since(seen) {
            missed = since
        } else {
            // Opened anew, or thousands of edits ago. What is different is all there is to go by.
            missed = YapNoteEdit.between(units, editing.units).map { [YapNoteShift($0)] } ?? []
        }
    }

    /// `editing` is on screen. Returns whether the cursor is somewhere else than it was there:
    /// the page follows it then, and otherwise stays where it was scrolled to.
    @discardableResult
    public mutating func show(_ editing: YapNoteEditing) -> Bool {
        defer { self = YapNoteOnScreen(editing) }
        return selection != editing.selection
    }

    /// Puts what was typed on screen, which says `text` now, into `note`. That has to be the note
    /// itself and not a copy from a while ago: words can have been heard that nobody was told of
    /// yet, and what was typed is moved along with those too.
    ///
    /// - Parameter selection: where the keyboard left the cursor. It stays there only if that is a
    ///   place in the note too.
    public mutating func take(
        _ text: some YapNoteCharacters, proposed: YapNoteEdit? = nil, selection: YapNoteSelection,
        into note: inout YapNoteEditing
    ) {
        follow(note)
        var edit = YapNoteEdit.between(
            units, text, proposed: proposed, cursor: selection.isCursor ? selection.start : nil
        )
        for other in missed { edit = edit?.rebased(over: other) }
        if let edit { note.input(edit, after: isBehind ? nil : selection) }
    }

    /// Where a place on screen is in `note`, which is the note itself, as for `take`.
    public mutating func place(_ place: Int, in note: YapNoteEditing) -> Int {
        follow(note)
        return missed.reduce(place) { place, edit in
            place >= edit.end ? place + edit.change : min(place, edit.start)
        }
    }
}

/// One note being written: its text, how it looks, and the way back. A text view only knows
/// plain text. Every change to it passes through `input`, which moves the formatting along and
/// keeps the title a line of its own.
public struct YapNoteEditing: Sendable {
    private var note: YapNote
    /// The first line is the title, and there is always a line break after it.
    public private(set) var units: [UInt16]
    public private(set) var selection: YapNoteSelection
    public private(set) var marks: [YapNoteMark]
    /// Every edit of `units`, for a text view that is behind.
    private(set) var log = YapNoteLog()
    public var paper: Int
    public var isPinned: Bool

    /// Chosen with nothing selected: how the next thing typed will look.
    private var typing: Set<YapNoteStyle>?
    /// Where `typing` was chosen. It is off again once the cursor goes elsewhere.
    private var typingAt = -1

    /// The latest stretch gone over with the marker, for the editor to sweep in.
    public private(set) var swept: YapNoteMark?
    /// Moves with every sweep, so the same words gone over twice are swept twice.
    public private(set) var sweepCount = 0

    /// Milliseconds, for how fast letters follow each other. Tests have a clock of their own.
    private let clock: @Sendable () -> Int64

    public init(_ note: YapNote, clock: @escaping @Sendable () -> Int64 = { YapNote.now() }) {
        let titled = note.withTitle()
        self.note = titled
        self.clock = clock
        units = titled.text.noteUnits
        selection = YapNoteSelection(titled.text.utf16.count)
        marks = titled.marks
        paper = titled.paper
        isPinned = titled.isPinned
    }

    public var id: UUID { note.id }
    public var text: String { YapNoteText.string(units) }
    /// How far along it is as a draft. `nil` for a note that is kept.
    public var draft: YapNoteDraft? {
        get { note.draft }
        set { note.draft = newValue }
    }

    private var titleEnd: Int { units.firstIndex(of: YapNoteText.lineBreak) ?? units.count }
    public var titleIsEmpty: Bool { units.first == YapNoteText.lineBreak }
    public var bodyIsEmpty: Bool { titleEnd == units.count - 1 }
    public var isBlank: Bool { units.allSatisfy(YapNoteText.isSpace) }

    /// What is on for the selection, or for what would be typed.
    public var styles: Set<YapNoteStyle> {
        let chosen = selection.isCursor && selection.start == typingAt ? typing : nil
        let here = chosen ?? YapNoteText.styles(in: units, marks, selection.start, selection.end)
        return selection.end <= titleEnd ? here.subtracting(YapNoteStyle.lines).union([.title]) : here
    }

    public var list: YapNoteList? {
        guard selection.start > titleEnd else { return nil }
        return YapNoteText.prefix(units, YapNoteText.lineStart(units, selection.start))?.kind
    }

    /// The note cut up wherever its look changes.
    public var runs: [YapNoteRun] { YapNoteText.runs(units, marks, isTitled: true) }

    /// The note as it is now, dated `now` if anything written in it changed.
    public mutating func current(now: Int64? = nil) -> YapNote {
        var next = note
        next.text = text
        next.marks = marks
        next.paper = paper
        next.isPinned = isPinned
        if next.text != note.text || next.marks != note.marks { next.updatedAtMillis = now ?? clock() }
        note = next
        return next
    }

    public mutating func startWithTitle() { selection = YapNoteSelection(0) }

    // MARK: - Typing

    /// The cursor went elsewhere, or something was selected.
    public mutating func select(_ next: YapNoteSelection) {
        selection = YapNoteSelection(min(max(next.start, 0), units.count), min(max(next.end, 0), units.count))
        if !selection.isCursor || selection.start != typingAt { typing = nil }
    }

    /// A change as a keyboard makes it. What comes of it can be more or less than what was
    /// typed: the next item of a list, or nothing but a cursor that moved.
    ///
    /// - Parameter after: where the keyboard left the cursor. Behind the new text for `nil`.
    public mutating func input(_ typed: YapNoteEdit, after: YapNoteSelection? = nil) {
        // A line ends in one way here, whatever the text that was pasted ends its own in.
        let edit = YapNoteEdit(
            min(max(typed.start, 0), units.count), min(max(typed.end, typed.start, 0), units.count),
            Self.withPlainBreaks(typed.text)
        )
        let proposed = edit.length == typed.length ? after : nil
        guard !edit.isInsertion || !edit.text.isEmpty else {
            if let after { select(after) }
            return
        }
        let border = titleEnd
        // Return after the title goes on to the note, and deleting back from there goes up to it.
        if edit == YapNoteEdit(border, border, "\n") {
            selection = YapNoteSelection(border + 1)
            return
        }
        if edit == YapNoteEdit(border, border + 1, "") {
            selection = YapNoteSelection(border)
            return
        }
        let hadAddedBreak = dictation?.addedBreak != nil
        followDictation(edit)

        let before = moment
        var moved = YapNoteText.after(marks, edit, typing: edit.start == typingAt ? typing : nil)
        replace(edit)
        let end = edit.start + edit.length
        selection = proposed.map { YapNoteSelection(min($0.start, units.count), min($0.end, units.count)) }
            ?? YapNoteSelection(end)
        // The title's line went with what was around it: what is left before the cursor is the
        // title now.
        let isJoined = edit.start <= border && edit.end > border && !edit.text.contains("\n")
        if isJoined {
            let at = selection, words = dictation
            moved = make(YapNoteEdit(end, end, "\n"), moved)
            selection = at
            // Words still to come where the cursor is go before it as well.
            if let words, words.start == end, words.end == end { dictation = words }
            // The one a dictation had put there went, and this one is there instead of it.
            if hadAddedBreak, dictation?.addedBreak == nil {
                dictation?.addedBreak = end
                dictation?.isOverTitleEnd = true
            }
        }
        remember(before, edit)

        let cursor = selection.start
        if selection.isCursor, !isJoined, cursor > titleEnd {
            if edit.text == "\n" {
                // Out of the middle of the title there is no list to go on with.
                if YapNoteText.lineStart(units, cursor - 1) > 0,
                   let next = YapNoteText.afterBreak(units, cursor - 1) {
                    moved = make(next, moved)
                }
                for next in YapNoteText.renumber(units, selection.start) { moved = make(next, moved) }
            } else if edit.text.hasSuffix(" "), edit.isInsertion,
                      let (next, style) = YapNoteText.shortcut(units, cursor) {
                moved = make(next, moved)
                if let style { chooseNext([style], at: next.start) } else { typing = nil }
                marks = settle(moved)
                return
            }
        }
        // What was chosen for the next letter has been typed: from here on it carries itself. A
        // space before the word is not it: that is never bold, so the choice waits behind it.
        let isWaiting = edit.text.utf16.allSatisfy { YapNoteText.isSpace($0) && $0 != YapNoteText.lineBreak }
        if !isWaiting || edit.start != typingAt && !edit.text.isEmpty {
            typing = nil
        } else if typing != nil {
            typingAt = selection.start
        }
        marks = settle(moved)
    }

    /// The same for something of its own, that does not go on in bold because the words before it are.
    mutating func inputPlain(_ typed: YapNoteEdit) {
        chooseNext([], at: typed.start)
        input(typed)
    }

    private static func withPlainBreaks(_ text: String) -> String {
        guard text.utf16.contains(where: { $0 == 0x0D || $0 == 0x2028 || $0 == 0x2029 }) else { return text }
        return text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n").replacingOccurrences(of: "\u{2029}", with: "\n")
    }

    /// `YapNoteText.settle`, with the first line always the title and nothing else.
    private func settle(_ marks: [YapNoteMark]) -> [YapNoteMark] {
        let end = titleEnd
        let rest = YapNoteText.settle(units, marks.filter { !($0.style.isWholeLine && $0.start <= end) })
        return end > 0 ? YapNoteText.tidy(rest + [YapNoteMark(.title, 0, end)]) : rest
    }

    private mutating func replace(_ edit: YapNoteEdit) {
        log.add(YapNoteShift(edit))
        units.replaceSubrange(edit.start..<edit.end, with: Array(edit.text.utf16))
    }

    /// Makes an edit of the note's own, with the selection and a dictation going along with the
    /// words.
    private mutating func make(_ edit: YapNoteEdit, _ marks: [YapNoteMark]) -> [YapNoteMark] {
        followDictation(edit)
        replace(edit)
        func follow(_ place: Int) -> Int {
            place >= edit.end ? place + edit.change : min(place, edit.start + edit.length)
        }
        selection = YapNoteSelection(follow(selection.start), follow(selection.end))
        return YapNoteText.after(marks, edit, typing: edit.isInsertion ? [] : nil)
    }

    private mutating func chooseNext(_ styles: Set<YapNoteStyle>, at place: Int) {
        typing = styles
        typingAt = place
    }

    // MARK: - Formatting

    public mutating func toggle(_ style: YapNoteStyle) {
        if style.isWholeLine { return setLine(styles.contains(style) ? nil : style) }
        if selection.isCursor { return chooseNext(styles.symmetricDifference([style]), at: selection.start) }
        remember(nil)
        marks = YapNoteText.toggle(marks, style, selection.start, selection.end)
        if style == .highlight, styles.contains(style) {
            swept = YapNoteMark(style, selection.start, selection.end)
            sweepCount += 1
        }
    }

    /// Title, heading, or neither, for every line the selection touches.
    public mutating func setLine(_ style: YapNoteStyle?) {
        guard selection.end > titleEnd else { return }
        remember(nil)
        var next = marks
        var isEmpty = true
        for line in YapNoteText.lines(units, from: selection.start, to: selection.end) {
            let start = line.lowerBound, end = line.upperBound
            next.removeAll { $0.style.isWholeLine && $0.start < max(end, start + 1) && $0.end > start }
            guard end > start else { continue }
            isEmpty = false
            if let style { next.append(YapNoteMark(style, start, end)) }
        }
        marks = settle(next)
        // Nothing on the line to show it yet: it is for what is typed next.
        if isEmpty {
            chooseNext(styles.subtracting(YapNoteStyle.lines).union(style.map { [$0] } ?? []), at: selection.start)
        } else {
            typing = nil
        }
    }

    public mutating func setList(_ kind: YapNoteList) {
        // A title cannot be a list: asked for there, it starts under it.
        let body = titleEnd + 1
        if selection.start < body { selection = YapNoteSelection(body, max(selection.end, body)) }
        remember(nil)
        apply(YapNoteText.setList(units, selection.start, selection.end, kind))
    }

    /// Ticks or clears the box on the line at `place`. Returns whether it is ticked now.
    @discardableResult
    public mutating func tick(at place: Int) -> Bool {
        let start = YapNoteText.lineStart(units, place)
        guard start > titleEnd, let kind = YapNoteText.prefix(units, start)?.kind, kind.isBox else { return false }
        remember(nil)
        let at = selection
        apply([YapNoteEdit(start, start + 2, kind == .done ? YapNoteText.todo : YapNoteText.done)])
        selection = at
        return kind == .todo
    }

    /// Edits of the note's own, one after another.
    mutating func apply(_ edits: [YapNoteEdit]) {
        var next = marks
        for edit in edits { next = make(edit, next) }
        marks = settle(next)
    }

    /// Makes this the note `next` is. See `adopt`.
    mutating func take(_ next: YapNote) -> Bool {
        let looks = settle(next.marks)
        let edit = YapNoteEdit.between(units, next.text)
        guard edit != nil || looks != marks || next.paper != paper || next.isPinned != isPinned else {
            note = next
            return false
        }
        if edit != nil || looks != marks { remember(nil) }
        if let edit { _ = make(edit, marks) }
        marks = settle(next.marks)
        paper = next.paper
        isPinned = next.isPinned
        note = next
        // As it is here, or it would seem written in the next time anybody asks.
        note.marks = marks
        return true
    }

    /// The cursor `steps` characters along, for a drag on the space bar.
    public mutating func moveCursor(_ steps: Int) {
        let from = steps < 0 ? selection.start : selection.end
        selection = YapNoteSelection(min(max(from + steps, 0), units.count))
    }

    // MARK: - The Way Back

    private struct Moment: Sendable {
        var units: [UInt16]
        var marks: [YapNoteMark]
        var selection: YapNoteSelection
        /// How much of the log had happened.
        var logged: Int
    }

    private var moment: Moment { Moment(units: units, marks: marks, selection: selection, logged: log.count) }

    /// The words and their looks as they were at `moment`.
    private mutating func goBack(to moment: Moment) {
        if !log.takeBack(to: moment.logged), let edit = YapNoteEdit.between(units, moment.units) {
            log.add(YapNoteShift(edit))
        }
        units = moment.units
        marks = moment.marks
    }

    private static let mostUndos = 100
    private var undos: [Moment] = []
    private var redos: [Moment] = []
    private var rememberedAt: Int64 = 0
    private var hasHeard = false

    public var canUndo: Bool { !undos.isEmpty }
    public var canRedo: Bool { !redos.isEmpty }

    /// Words are being spoken into it. The guesses on the way to what was said are one thing to
    /// undo.
    public private(set) var isSpeaking = false

    private mutating func setSpeaking(_ speaking: Bool) {
        guard speaking != isSpeaking else { return }
        isSpeaking = speaking
        hasHeard = false
        rememberedAt = 0
    }

    private mutating func remember(_ typed: YapNoteEdit?) {
        remember(moment, typed)
    }

    /// Remembers `before`, unless it is the middle of a word: undo goes a few words at a time.
    private mutating func remember(_ before: Moment, _ typed: YapNoteEdit?) {
        let now = clock()
        let isNextLetter = typed.map {
            $0.length == 1 && !$0.text.utf16.allSatisfy(YapNoteText.isSpace) && now - rememberedAt < 1_500
        } ?? false
        let goesOn = hasHeard || isNextLetter
        hasHeard = isSpeaking
        rememberedAt = now
        redos.removeAll()
        if goesOn, !undos.isEmpty { return }
        undos.append(before)
        if undos.count > Self.mostUndos { undos.removeFirst() }
    }

    public mutating func undo() { step(from: \.undos, to: \.redos) }
    public mutating func redo() { step(from: \.redos, to: \.undos) }

    private mutating func step(
        from: WritableKeyPath<YapNoteEditing, [Moment]>, to: WritableKeyPath<YapNoteEditing, [Moment]>
    ) {
        guard let moment = self[keyPath: from].popLast() else { return }
        // What is still being said has nowhere to go once its place is gone.
        endDictation()
        self[keyPath: to].append(self.moment)
        // Words that come back are not left selected: the next letter would wipe them out again.
        selection = moment.units == units ? moment.selection : YapNoteSelection(moment.selection.end)
        goBack(to: moment)
        typing = nil
        rememberedAt = 0
    }

    // MARK: - Dictation

    /// The dictation that may write here, and where its words are.
    private struct Dictation: Sendable {
        var token: UUID
        var start: Int
        var end: Int
        /// There are words of it in the note.
        var hasWords = false
        /// What was selected and is spoken over, and how it looked, counted from its start.
        var replaced: [UInt16] = []
        var replacedMarks: [YapNoteMark] = []
        /// The end of the title is in `replaced`.
        var isOverTitleEnd = false
        /// Where a line break is that was only put there because the title had lost its own.
        var addedBreak: Int?
        /// The note before its first word, for as long as nobody else has changed it since.
        var before: Moment?
        /// How much of the log had happened once its last words were in, and how the note looked.
        /// The words of the note do not tell: others can have made them the same again, with the
        /// place of the dictation moved.
        var leftAt = 0
        var leftMarks: [YapNoteMark] = []
    }

    private var dictation: Dictation?

    /// Starts a dictation at the cursor, or over what is selected. Only what is heard with the
    /// token this returns gets in: words that come back after the note was closed, sealed or
    /// spoken into again are for a dictation that is over.
    public mutating func beginDictation() -> UUID {
        endDictation()
        let dictation = Dictation(token: UUID(), start: selection.start, end: selection.end)
        self.dictation = dictation
        setSpeaking(true)
        return dictation.token
    }

    public func isDictating(_ token: UUID) -> Bool { dictation?.token == token }

    /// Puts `text`, everything heard so far, in place of what was heard before it. When that is
    /// nothing after all, what was spoken over is there again. Returns `false`, with nothing
    /// changed, when that dictation is over.
    @discardableResult
    public mutating func hear(_ text: String, token: UUID) -> Bool {
        guard var words = dictation, words.token == token else { return false }
        // Every edit moves it along. If one ever did not, its place is not known, and words are
        // not to be written over others.
        guard words.start >= 0, words.start <= words.end, words.end <= units.count else {
            endDictation()
            return false
        }
        let heard = Self.withPlainBreaks(text).trimmingCharacters(in: .whitespacesAndNewlines)
        if !words.hasWords {
            guard !heard.isEmpty else { return true }
            let start = words.start, end = words.end
            words.before = moment
            words.replaced = Array(units[start..<end])
            words.replacedMarks = marks
                .map { YapNoteMark($0.style, max($0.start, start) - start, min($0.end, end) - start) }
                .filter { $0.end > $0.start }
            words.isOverTitleEnd = start <= titleEnd && titleEnd < end
        } else if words.leftAt != log.count || words.leftMarks != marks {
            words.before = nil
        }

        if heard.isEmpty, let before = words.before {
            // Nobody has touched it: it is that note again, to the letter.
            remember(nil)
            goBack(to: before)
            words.end = words.start + words.replaced.count
            words.addedBreak = nil
            selection = YapNoteSelection(words.end)
            typing = nil
        } else {
            write(heard, &words)
        }
        words.hasWords = !heard.isEmpty
        words.leftAt = log.count
        words.leftMarks = marks
        dictation = words
        return true
    }

    /// Puts `heard` where the words of the dictation are, or what was there before them for
    /// nothing. The line break that ends the title is put there and taken away here, and not as
    /// for something typed: the next guess can have one of its own, or none any more.
    private mutating func write(_ heard: String, _ words: inout Dictation) {
        let start = words.start
        var text = heard.isEmpty ? YapNoteText.string(words.replaced) : heard
        let needsBreak = !text.utf16.contains(YapNoteText.lineBreak) && (words.isOverTitleEnd || !units.indices.contains {
            units[$0] == YapNoteText.lineBreak && !(start..<words.end).contains($0) && $0 != words.addedBreak
        })
        if !heard.isEmpty {
            // Apart from the words on either side of it.
            if start > 0, !YapNoteText.isSpace(units[start - 1]) { text = " " + text }
            let isAtBreak = words.addedBreak == words.end
            let next = isAtBreak && !needsBreak ? words.end + 1 : words.end
            let isBreakNext = needsBreak && (isAtBreak || words.addedBreak == nil)
            if !isBreakNext, next < units.count, Self.isWord(units[next]) { text += " " }
        }

        let before = moment
        var moved = marks
        var last: YapNoteEdit?
        // Only what is different from the last guess, so what was bold in it still is.
        if var edit = YapNoteEdit.between(Array(units[start..<words.end]), text) {
            edit.start += start
            edit.end += start
            moved = YapNoteText.after(moved, edit, typing: edit.start == typingAt ? typing : nil)
            replace(edit)
            words.end += edit.change
            words.addedBreak? += edit.change
            last = edit
        }
        if needsBreak, words.addedBreak == nil {
            let edit = YapNoteEdit(words.end, words.end, "\n")
            moved = YapNoteText.after(moved, edit, typing: [])
            replace(edit)
            words.addedBreak = words.end
            last = last ?? edit
        } else if !needsBreak, let place = words.addedBreak {
            let edit = YapNoteEdit(place, place + 1, "")
            moved = YapNoteText.after(moved, edit)
            replace(edit)
            words.addedBreak = nil
            last = last ?? edit
        }
        guard let last else { return }
        remember(before, last)
        selection = YapNoteSelection(words.end)
        typing = nil
        if heard.isEmpty {
            // Looking as it did, and not like the words that were there meanwhile.
            moved = moved.flatMap { mark in
                [YapNoteMark(mark.style, mark.start, min(mark.end, start)),
                 YapNoteMark(mark.style, max(mark.start, words.end), mark.end)].filter { $0.end > $0.start }
            } + words.replacedMarks.map { YapNoteMark($0.style, $0.start + start, $0.end + start) }
            // Whatever ends the title now is the note's own.
            words.addedBreak = nil
        }
        marks = settle(moved)
    }

    /// No more words for the dictation with this token, or for any with `nil`. What was heard
    /// stays.
    public mutating func endDictation(_ token: UUID? = nil) {
        guard let dictation, token == nil || dictation.token == token else { return }
        self.dictation = nil
        setSpeaking(false)
    }

    /// Something else was written while a dictation is going on. Before its words, they move
    /// along. In the middle of them it is over: the next guess would undo what was just put right.
    private mutating func followDictation(_ edit: YapNoteEdit) {
        guard let place = dictation else { return }
        if let added = place.addedBreak, edit.start <= added {
            dictation?.addedBreak = edit.end <= added ? added + edit.change : nil
            // Somebody took it away. It is not put back at the next guess.
            if edit.end > added { dictation?.isOverTitleEnd = false }
        }
        if edit.end <= place.start {
            dictation?.start += edit.change
            dictation?.end += edit.change
        } else if edit.start < place.end {
            endDictation()
        }
    }

    private static func isWord(_ unit: UInt16) -> Bool {
        // Half of an emoji is not a letter, and still wants a space.
        guard let scalar = Unicode.Scalar(unit) else { return true }
        return CharacterSet.alphanumerics.contains(scalar)
    }
}
