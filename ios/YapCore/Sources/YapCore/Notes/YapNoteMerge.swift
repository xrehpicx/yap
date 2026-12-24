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
        // Pasted on the keyboard while it was open in Yap, or kept as a note here.
        next.draft = draft == base.draft ? stored.draft : draft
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

    /// What it says, with or without a box, whatever its number is and whether it is ticked.
    struct Saying: Hashable {
        let isBox: Bool
        let words: [UInt16]
    }

    var saying: Saying {
        let words = words.drop(while: YapNoteText.isSpace)
        let end = words.lastIndex { !YapNoteText.isSpace($0) }.map { $0 + 1 } ?? words.startIndex
        return Saying(isBox: isDone != nil, words: Array(words[words.startIndex..<end]))
    }

    /// How much two lines have in common. More of the shorter one counts first, then more words.
    /// How long the longer one is says nothing.
    struct Closeness: Comparable {
        let part: Double
        let shared: Int

        static func < (one: Closeness, other: Closeness) -> Bool {
            (one.part, one.shared) < (other.part, other.shared)
        }
    }

    /// How close what two lines say is, where one can be the other with some of its words changed.
    /// `nil` for another thing altogether.
    static func closeness(_ one: [UInt16], _ other: [UInt16]) -> Closeness? {
        let shorter = min(one.count, other.count)
        let head = zip(one, other).prefix { $0 == $1 }.count
        let tail = min(zip(one.reversed(), other.reversed()).prefix { $0 == $1 }.count, shorter - head)
        guard head + tail > 0, (head + tail) * 2 >= shorter else { return nil }
        return Closeness(part: Double(head + tail) / Double(shorter), shared: head + tail)
    }

    /// The one of `places` that is closest. `nil` when none is close, or no single one is closest.
    static func closest(of places: [Int], by closeness: (Int) -> Closeness?) -> Int? {
        var best: (place: Int, closeness: Closeness)?, isOnlyOne = false
        for place in places {
            guard let new = closeness(place) else { continue }
            if let old = best?.closeness, new <= old {
                if new == old { isOnlyOne = false }
            } else {
                best = (place, new)
                isOnlyOne = true
            }
        }
        return isOnlyOne ? best?.place : nil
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

    /// Where the lines of `old` are in `here`: also those that were moved, and those with a box
    /// whose words were changed where they stand.
    private static func followed(_ old: [YapNoteMergeLine], into here: [YapNoteMergeLine]) -> [Int?] {
        let inOrder = YapNoteMergeLine.places(of: old, in: here)
        var places = inOrder
        var taken = Set(inOrder.compactMap { $0 })

        // Moved: gone from its place, and there in another. Only when there is one such line on
        // either side. Of two that say the same nobody can tell which is which.
        let gone = Dictionary(grouping: old.indices.filter { inOrder[$0] == nil && !old[$0].isFree }) { old[$0].saying }
        let new = Dictionary(grouping: here.indices.filter { !taken.contains($0) && !here[$0].isFree }) { here[$0].saying }
        for (saying, lines) in gone where lines.count == 1 {
            guard let there = new[saying], there.count == 1 else { continue }
            places[lines[0]] = there[0]
            taken.insert(there[0])
        }

        // Changed: between the same neighbours, which are those that were not moved. A line whose
        // very words are still here, with or without a box, was not changed but moved, and one of
        // two that said the same is not to be told from the other: neither is looked for among
        // those like it. Nor is a line that says what another one said a changed one.
        let said = Dictionary(old.map { ($0.saying, 1) }, uniquingKeysWith: +)
        let oldWords = Set(said.keys.map(\.words)), newWords = Set(new.keys.map(\.words))
        let was = old.map(\.saying.words), now = here.map(\.saying.words)
        var index = 0, next = 0
        while index < old.count {
            if let place = inOrder[index] {
                next = place + 1
                index += 1
                continue
            }
            let after = inOrder[index...].firstIndex { $0 != nil } ?? old.count
            let end = after < old.count ? inOrder[after] ?? here.count : here.count
            // All that is not accounted for between the two, but for the title, which stays one.
            // Those that are not looked for, or have no box, are here too: a line may be theirs.
            let gap = (index..<after).filter { $0 > 0 && places[$0] == nil && !old[$0].isFree }
            let open = (next..<max(next, end)).filter {
                $0 > 0 && !taken.contains($0) && !here[$0].isFree && !oldWords.contains(now[$0])
            }
            for line in gap where old[line].isDone != nil && said[old[line].saying] == 1 && !newWords.contains(was[line]) {
                // Each has to be the closest to the other, and the only one that close.
                guard let place = YapNoteMergeLine.closest(of: open, by: { YapNoteMergeLine.closeness(was[line], now[$0]) }),
                      here[place].isDone != nil,
                      YapNoteMergeLine.closest(of: gap, by: { YapNoteMergeLine.closeness(was[$0], now[place]) }) == line
                else { continue }
                places[line] = place
            }
            index = after
        }
        return places
    }
}
