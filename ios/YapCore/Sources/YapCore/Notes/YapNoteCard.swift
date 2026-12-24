import Foundation

// A note as the keyboard's card has it: a few lines to look at, tick and type somewhere else. The
// keyboard writes no whole notes. It adds a line or ticks a box, in the note as the file has it at
// that moment, so what is written in Yap meanwhile is never written over.

/// One line of a note, without its list mark.
public struct YapNoteLine: Equatable, Identifiable, Sendable {
    /// Which line of the note it is, counted from the title.
    public let id: Int
    /// The line as it is in the note.
    public let raw: String
    public let list: YapNoteList?
    /// "•" or "2." in front of it. Empty for a box, which is drawn, and for plain text.
    public let label: String
    public let text: String
    public var isTitle: Bool { id == 0 }
    public var isDone: Bool { list == .done }
}

/// The note that is open on the card.
public struct YapNoteCard: Equatable, Identifiable, Sendable {
    /// The most of a note that is put on the card, or typed into a field, in UTF-16 units. A text
    /// field in another app can take seconds over more, with the keyboard waiting for it.
    public static let maximumLength = 20_000

    public let id: UUID
    public let title: String
    /// Those with something on them.
    public let lines: [YapNoteLine]
    /// How many boxes are ticked, of how many.
    public let done: Int
    public let boxes: Int
    /// The whole of it, to type. `nil` when it is longer than fits here, and `lines` is its start.
    public let text: String?
    /// A Scratchpad draft, and how far along it is.
    public let draft: YapNoteDraft?

    public init(_ note: YapNote) {
        let all = note.withTitle().text.noteUnits
        let isCut = all.count > Self.maximumLength
        // Whole lines, where it has any that short.
        let shown = isCut ? all[..<(all[..<Self.maximumLength].lastIndex(of: YapNoteText.lineBreak) ?? Self.maximumLength)] : all[...]
        id = note.id
        title = note.title
        draft = note.draft
        lines = YapNoteLine.lines(of: Array(shown)).filter { !$0.text.isEmpty || $0.list?.isBox == true }
        let progress = YapNoteText.progress(all)
        done = progress?.done ?? 0
        boxes = progress?.all ?? 0
        text = isCut ? nil : note.forShow().text
    }

    public var isBlank: Bool { lines.isEmpty && text?.isEmpty != false }
    /// What is written next is most likely another thing to tick off.
    public var endsInBox: Bool { lines.last?.list?.isBox == true }
}

/// A note among the others.
public struct YapNoteSummary: Equatable, Identifiable, Sendable {
    static let maximumLength = 120

    public let id: UUID
    public let title: String
    /// What is under its title, on one line.
    public let detail: String
    public let isPinned: Bool
    public let done: Int
    public let boxes: Int
    public let draft: YapNoteDraft?
    public let updatedAtMillis: Int64

    public init(_ note: YapNote) {
        draft = note.draft
        updatedAtMillis = note.updatedAtMillis
        // Its start says what it is. A long one is not taken apart for that.
        let start = Array(note.text.utf16.prefix(YapNoteCard.maximumLength))
        let written = YapNoteLine.lines(of: start).map(\.text).filter { !$0.isEmpty }
        let progress = YapNoteText.progress(start)
        id = note.id
        title = String((written.first ?? "").prefix(Self.maximumLength))
        detail = String(written.dropFirst().prefix(8).joined(separator: " · ").prefix(Self.maximumLength))
        isPinned = note.isPinned
        done = progress?.done ?? 0
        boxes = progress?.all ?? 0
    }
}

extension YapNoteLine {
    static func lines(of units: [UInt16]) -> [YapNoteLine] {
        YapNoteText.lines(units).enumerated().map { index, line in
            // The title is no list, whatever it looks like.
            let mark = index == 0 ? nil : YapNoteText.prefix(units, line.lowerBound)
            let label: String
            switch mark?.kind {
            case .bullet: label = "•"
            case .number: label = "\(mark?.number ?? 0)."
            case .todo, .done, nil: label = ""
            }
            let text = units[min(line.lowerBound + (mark?.length ?? 0), line.upperBound)..<line.upperBound]
            return YapNoteLine(
                id: index, raw: YapNoteText.string(units[line]), list: mark?.kind, label: label,
                text: YapNoteText.string(text).trimmingCharacters(in: .whitespaces)
            )
        }
    }
}

// MARK: - What the Card Does to a Note

extension YapNote {
    /// `text` at the end of the note, on a line of its own: the title of one that has none yet,
    /// and in a list the next item of it. `nil` when there is nothing to add.
    ///
    /// - Parameter isBox: whether it is something to tick off. `nil` goes on with whatever the
    ///   last line is.
    public func adding(_ text: String, isBox: Bool? = nil, now: Int64 = YapNote.now()) -> YapNote? {
        var editing = YapNoteEditing(self) { now }
        guard editing.append(text, isBox: isBox) else { return nil }
        return editing.current(now: now)
    }

    /// The box on `line` ticked, or cleared. `nil` when there is no such line any more: the note
    /// was changed since it was shown, and another box is not ticked in its place.
    public func ticking(_ line: YapNoteLine, now: Int64 = YapNote.now()) -> YapNote? {
        var editing = YapNoteEditing(self) { now }
        let units = editing.units, lines = YapNoteText.lines(units)
        func isIt(_ range: Range<Int>) -> Bool { YapNoteText.string(units[range]) == line.raw }
        var place = lines.indices.contains(line.id) && isIt(lines[line.id]) ? lines[line.id] : nil
        if place == nil {
            // It moved. Where two are alike there is no telling which it was.
            let alike = lines.filter(isIt)
            if alike.count == 1 { place = alike[0] }
        }
        guard let place, line.list?.isBox == true else { return nil }
        editing.tick(at: place.lowerBound)
        let ticked = editing.current(now: now)
        return ticked.text == withTitle().text ? nil : ticked
    }
}

extension YapNoteEditing {
    /// Writes `text` under everything there is. Returns `false`, with nothing written, when
    /// there are no words in it. See `YapNote.adding`.
    @discardableResult
    public mutating func append(_ text: String, isBox: Bool? = nil) -> Bool {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let before = units, cursor = selection
        for line in lines { append(line: line, isBox: isBox) }
        // The cursor is somebody else's.
        select(cursor)
        return units != before
    }

    private mutating func append(line: String, isBox: Bool?) {
        // As it is typed in Yap: "[] milk" and "- milk".
        var words = line, isBox = isBox, isBullet = false
        for (typed, box) in [("[] ", true), ("[ ] ", true), ("- ", false), ("* ", false)] where "\(line) ".hasPrefix(typed) {
            words = String("\(line) ".dropFirst(typed.count)).trimmingCharacters(in: .whitespaces)
            isBox = box
            isBullet = !box
        }
        guard !words.isEmpty else { return }
        // Something in a list has its place under the title, and the title stays free.
        if isBlank, isBox != true, !isBullet { return inputPlain(YapNoteEdit(0, units.count - 1, words)) }

        let end = units.count, last = YapNoteText.lineStart(units, end)
        let mark = YapNoteText.prefix(units, last)
        // An item that was begun and has nothing on it yet is this one, unless it is of another kind.
        let isFree = units[min(last + (mark?.length ?? 0), end)..<end].allSatisfy(YapNoteText.isSpace)
        // The last thing that was written says what sort of a list this is.
        let above = isFree && mark == nil ? lastMark(before: last) : mark
        let next: String
        switch (isBox, isBullet) {
        case (true?, _): next = YapNoteText.todo
        case (_, true): next = YapNoteText.bullet
        case (nil, _) where above?.kind.isBox == true: next = YapNoteText.todo
        default:
            switch above?.kind {
            case .bullet: next = YapNoteText.bullet
            case .number: next = "\((above?.number ?? 0) + (isFree && mark != nil ? 0 : 1)). "
            case .todo, .done, nil: next = ""
            }
        }
        inputPlain(isFree ? YapNoteEdit(last, end, next + words) : YapNoteEdit(end, end, "\n" + next + words))
    }

    /// The list mark of the line right over the empty one at `place`. With a gap between them the
    /// list is over.
    private func lastMark(before place: Int) -> YapNotePrefix? {
        let above = YapNoteText.lineStart(units, place - 1)
        // The title is no list, whatever it looks like.
        return above > 0 ? YapNoteText.prefix(units, above) : nil
    }

    /// The note as somebody else has written it since, the keyboard's card for one. What is
    /// different is one edit like any other, so a page it is open on follows, with its cursor and
    /// a dictation in their places.
    ///
    /// Returns whether anything was different.
    @discardableResult
    public mutating func adopt(_ stored: YapNote) -> Bool {
        let next = stored.withTitle()
        guard next.id == id else { return false }
        return take(next)
    }
}
