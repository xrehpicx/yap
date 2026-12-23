import Foundation

// Two hands in one note: Yap has it open while Yap Keyboard adds a line to it or ticks a box.
// Yap writes whole notes, so before it does, what the keyboard did meanwhile is done again in
// what Yap is about to write.

extension YapNoteChange {
    /// The note as it is to be in the file, over the one that is `there` now. `nil` for none.
    func result(over there: YapNote?) -> YapNote? {
        switch self {
        case .put(let note, let base):
            guard let there, let base else { return note }
            return note.merging(there, since: base)
        case .remove(_, let base):
            // A line that nobody had seen when the note was thrown away is not thrown away with it.
            guard let there, let base, there.hasLines(notIn: base) else { return nil }
            return there
        }
    }

    /// This change, where `earlier` is not in the file yet: both of them in one.
    func following(_ earlier: YapNoteChange) -> YapNoteChange {
        switch self {
        case .put(let note, _): return .put(note, base: earlier.base)
        case .remove(let id, _): return .remove(id, base: earlier.base)
        }
    }

    private var base: YapNote? {
        switch self {
        case .put(_, let base), .remove(_, let base): return base
        }
    }
}

extension YapNote {
    /// This note, with what was done to the `stored` one since both of them were `base`.
    func merging(_ stored: YapNote, since base: YapNote) -> YapNote {
        let old = base.withTitle(), theirs = stored.withTitle(), mine = withTitle()
        var next = self
        if !theirs.saysTheSame(as: old), !theirs.saysTheSame(as: mine) {
            if mine.saysTheSame(as: old) {
                next = stored
            } else {
                var editing = YapNoteEditing(self)
                editing.takeOver(from: old.text, to: theirs.text)
                next = editing.current(now: updatedAtMillis)
            }
        }
        next.paper = paper == base.paper ? stored.paper : paper
        next.isPinned = isPinned == base.isPinned ? stored.isPinned : isPinned
        next.updatedAtMillis = max(updatedAtMillis, stored.updatedAtMillis)
        return next
    }

    private func saysTheSame(as other: YapNote) -> Bool { text == other.text && marks == other.marks }

    /// Whether there are words here on a line that `base` does not have. A box that was ticked
    /// is the same line.
    func hasLines(notIn base: YapNote) -> Bool {
        let lines = YapNoteMergeLine.lines(of: withTitle().text)
        let known = YapNoteMergeLine.places(of: lines, in: YapNoteMergeLine.lines(of: base.withTitle().text))
        return zip(lines, known).contains { $1 == nil && !$0.isFree }
    }
}

/// A line of a note, to be found again in another version of it.
private struct YapNoteMergeLine {
    let range: Range<Int>
    let units: [UInt16]
    /// `nil` without a box.
    let isDone: Bool?
    /// What is written behind its list mark.
    let words: ArraySlice<UInt16>
    /// The line whether it is ticked or not.
    let key: [UInt16]

    /// Nothing is on it, but for a list mark perhaps.
    var isFree: Bool { words.allSatisfy(YapNoteText.isSpace) }

    static func lines(of text: String) -> [YapNoteMergeLine] {
        let units = text.noteUnits
        return YapNoteText.lines(units).enumerated().map { index, range in
            // The title is no list, whatever it looks like.
            let mark = index == 0 ? nil : YapNoteText.prefix(units, range.lowerBound)
            let line = Array(units[range]), isBox = mark?.kind.isBox == true
            return YapNoteMergeLine(
                range: range, units: line, isDone: isBox ? mark?.kind == .done : nil,
                words: line.dropFirst(mark?.length ?? 0),
                key: isBox ? YapNoteText.todo.noteUnits + line.dropFirst(2) : line
            )
        }
    }

    /// Where each of `lines` is in `others`, in order. `nil` for one that is not there.
    static func places(of lines: [YapNoteMergeLine], in others: [YapNoteMergeLine]) -> [Int?] {
        var gone: Set<Int> = [], new: Set<Int> = []
        for change in others.map(\.key).difference(from: lines.map(\.key)) {
            switch change {
            case .remove(let offset, _, _): gone.insert(offset)
            case .insert(let offset, _, _): new.insert(offset)
            }
        }
        var kept = others.indices.filter { !new.contains($0) }.makeIterator()
        return lines.indices.map { gone.contains($0) ? nil : kept.next() }
    }

    /// Whether this is `other` with some of its words changed, and not another thing altogether.
    func isLike(_ other: YapNoteMergeLine) -> Bool {
        let shorter = min(words.count, other.words.count)
        let head = zip(words, other.words).prefix { $0 == $1 }.count
        let tail = min(zip(words.reversed(), other.words.reversed()).prefix { $0 == $1 }.count, shorter - head)
        return head + tail > 0 && (head + tail) * 2 >= shorter
    }
}

extension YapNoteEditing {
    /// Does here what made `new` out of `old`: the boxes that were ticked or cleared, and the
    /// lines that were added, which is all the keyboard does to a note. What was written here
    /// stays. A box whose line is gone from here is not ticked in another's place.
    mutating func takeOver(from old: String, to new: String) {
        let old = YapNoteMergeLine.lines(of: old), new = YapNoteMergeLine.lines(of: new)
        let here = YapNoteMergeLine.lines(of: text)
        let inNew = YapNoteMergeLine.places(of: old, in: new)
        let inHere = Self.followed(old, into: here)

        var edits: [YapNoteEdit] = []
        for (index, line) in old.enumerated() {
            guard !line.isFree, let was = line.isDone, let isDone = inNew[index].flatMap({ new[$0].isDone }), isDone != was,
                  let place = inHere[index], here[place].isDone == was else { continue }
            let start = here[place].range.lowerBound
            edits.append(YapNoteEdit(start, start + 2, isDone ? YapNoteText.done : YapNoteText.todo))
        }

        let inOld = YapNoteMergeLine.places(of: new, in: old)
        // Those that were added here too are there already.
        var twice = Set(here.indices).subtracting(inHere.compactMap { $0 }).map { here[$0].key }
        var added: [Int: [String]] = [:]
        // Counted from the end, where the keyboard writes: what comes after the last line that was
        // there before belongs at the end, whatever was written there here.
        let last = inOld.lastIndex { $0 != nil } ?? -1
        var above: Int?
        for (index, line) in new.enumerated() {
            if let place = inOld[index] {
                above = inHere[place] ?? above
            } else if !line.isFree {
                if let known = twice.firstIndex(of: line.key) {
                    twice.remove(at: known)
                } else {
                    added[index > last ? here.count - 1 : above ?? 0, default: []].append(YapNoteText.string(line.units))
                }
            }
        }
        for (index, lines) in added {
            let line = here[index], words = lines.joined(separator: "\n")
            // One with nothing on it is there to be written on: the end of the note, or its title.
            let isFree = line.isFree && (index == here.count - 1 || index == 0)
            edits.append(isFree
                ? YapNoteEdit(line.range.lowerBound, line.range.upperBound, words)
                : YapNoteEdit(line.range.upperBound, line.range.upperBound, "\n" + words))
        }
        // The last first, so that none moves another.
        for edit in edits.sorted(by: { $0.start > $1.start }) {
            apply([edit])
            // A list counts on from the line above through what was added.
            if edit.change != 0 { apply(YapNoteText.renumber(units, max(edit.start - 1, 0))) }
        }
    }

    /// Where the lines of `old` are in `here`, those with a box also when their words were changed.
    private static func followed(_ old: [YapNoteMergeLine], into here: [YapNoteMergeLine]) -> [Int?] {
        var places = YapNoteMergeLine.places(of: old, in: here)
        var next = 0
        for index in old.indices {
            if let place = places[index] {
                next = place + 1
            } else if old[index].isDone != nil {
                let end = places[(index + 1)...].lazy.compactMap { $0 }.first ?? here.count
                guard next < end, let place = (next..<end).first(where: {
                    here[$0].isDone != nil && here[$0].isLike(old[index])
                }) else { continue }
                places[index] = place
                next = place + 1
            }
        }
        return places
    }
}
