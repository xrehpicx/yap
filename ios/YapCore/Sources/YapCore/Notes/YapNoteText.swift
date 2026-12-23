import Foundation

// What typing, deleting and formatting do to a note. Plain functions over text and marks: the
// editor shows the result, whether it is in Yap or, later, in Yap Keyboard.
//
// Every place in a text is counted in UTF-16 units, as a text view counts them.

/// How a stretch of a note looks. Whole-line ones belong to lines, never to part of one.
public enum YapNoteStyle: String, Codable, CaseIterable, Comparable, Sendable {
    case bold, italic, underline, strike, highlight, title, heading

    public var isWholeLine: Bool { self == .title || self == .heading }

    public static let lines: Set<YapNoteStyle> = [.title, .heading]

    private var order: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    public static func < (one: YapNoteStyle, other: YapNoteStyle) -> Bool { one.order < other.order }
}

/// `style` from `start` up to but not including `end`.
public struct YapNoteMark: Codable, Hashable, Sendable {
    public var style: YapNoteStyle
    public var start: Int
    public var end: Int

    public init(_ style: YapNoteStyle, _ start: Int, _ end: Int) {
        self.style = style
        self.start = start
        self.end = end
    }
}

public enum YapNoteList: Equatable, Sendable {
    case bullet, number, todo, done

    /// A line with a box in front of it, ticked or not.
    public var isBox: Bool { self == .todo || self == .done }
}

/// The start of a line in a list: "• ", "3. ", "☐ " or "☑ ". It is part of the text, so it
/// survives being copied anywhere.
public struct YapNotePrefix: Equatable, Sendable {
    public var kind: YapNoteList
    public var length: Int
    public var number = 0
}

/// Puts `text` in place of what is from `start` to `end`.
public struct YapNoteEdit: Equatable, Sendable {
    public var start: Int
    public var end: Int
    public var text: String

    public init(_ start: Int, _ end: Int, _ text: String) {
        self.start = start
        self.end = end
        self.text = text
    }

    public var length: Int { text.utf16.count }
    public var change: Int { length - (end - start) }
    var isInsertion: Bool { start == end }
}

/// A stretch of a note that looks the same all the way.
public struct YapNoteRun: Equatable, Sendable {
    public enum Part: Equatable, Sendable {
        case text
        /// "• " or "3. ".
        case marker
        /// "☐ " or "☑ ": a box is drawn over it.
        case box(done: Bool)
        /// What is written after a ticked box.
        case doneText
    }

    public var start: Int
    public var end: Int
    public var styles: Set<YapNoteStyle>
    public var part: Part
}

/// Text that can be read by its UTF-16 units: a `String`, or the units themselves where they
/// are at hand.
public protocol YapNoteCharacters {
    var noteUnits: [UInt16] { get }
}

extension String: YapNoteCharacters {
    public var noteUnits: [UInt16] { Array(utf16) }
}

extension Array: YapNoteCharacters where Element == UInt16 {
    public var noteUnits: [UInt16] { self }
}

public enum YapNoteText {
    public static let bullet = "• "
    public static let todo = "☐ "
    public static let done = "☑ "

    static let lineBreak: UInt16 = 0x0A
    private static let space: UInt16 = 0x20

    // MARK: - Marks

    /// `marks` once `edit` is made. New text looks like what it replaced, or else like what it
    /// follows, unless `typing` says how it should look.
    public static func after(
        _ marks: [YapNoteMark], _ edit: YapNoteEdit, typing: Set<YapNoteStyle>? = nil
    ) -> [YapNoteMark] {
        let from = edit.start, to = edit.end
        let inserted = Array(edit.text.utf16)
        let insertedEnd = from + inserted.count
        let moved = marks.compactMap { mark -> YapNoteMark? in
            let start: Int
            if mark.start < from || (mark.start == from && to > from) {
                start = mark.start
            } else if mark.start >= to {
                start = mark.start + edit.change
            } else {
                start = insertedEnd
            }
            let end: Int
            if mark.end < from {
                end = mark.end
            } else if mark.end == to, mark.style.isWholeLine, let line = inserted.firstIndex(of: lineBreak) {
                // A title ends with its line: what you type after Return is ordinary.
                end = from + line
            } else if mark.end >= to {
                end = mark.end + edit.change
            } else {
                end = from
            }
            return end > start ? YapNoteMark(mark.style, start, end) : nil
        }
        guard let typing, !inserted.isEmpty else { return tidy(moved) }
        var result = moved
        // A swiped word brings the space before it along; that is not part of what is bold.
        let word = from + inserted.prefix(while: isSpace).count
        for style in YapNoteStyle.allCases {
            if style.isWholeLine, !typing.contains(style) { continue }
            result = without(result, style, from, insertedEnd)
            if typing.contains(style) {
                result.append(YapNoteMark(style, style.isWholeLine ? from : word, insertedEnd))
            }
        }
        return tidy(result)
    }

    /// Marks of one style joined where they touch, in order, and none past `length`.
    public static func tidy(_ marks: [YapNoteMark], length: Int = .max) -> [YapNoteMark] {
        var tidied: [YapNoteMark] = []
        for (style, all) in Dictionary(grouping: marks, by: \.style) {
            var open: YapNoteMark?
            for mark in all.sorted(by: { $0.start < $1.start }) {
                let start = min(max(mark.start, 0), length), end = min(max(mark.end, 0), length)
                guard end > start else { continue }
                if let last = open, start <= last.end {
                    open?.end = max(last.end, end)
                } else {
                    if let open { tidied.append(open) }
                    open = YapNoteMark(style, start, end)
                }
            }
            if let open { tidied.append(open) }
        }
        return tidied.sorted { ($0.start, $0.style) < ($1.start, $1.style) }
    }

    /// Whether all of `start` to `end` has `style`.
    public static func covers(_ marks: [YapNoteMark], _ style: YapNoteStyle, _ start: Int, _ end: Int) -> Bool {
        end > start && marks.contains { $0.style == style && $0.start <= start && $0.end >= end }
    }

    /// On if any of it is off, off if all of it is on.
    public static func toggle(_ marks: [YapNoteMark], _ style: YapNoteStyle, _ start: Int, _ end: Int) -> [YapNoteMark] {
        guard end > start else { return marks }
        return covers(marks, style, start, end)
            ? tidy(without(marks, style, start, end))
            : tidy(marks + [YapNoteMark(style, start, end)])
    }

    private static func without(
        _ marks: [YapNoteMark], _ style: YapNoteStyle, _ start: Int, _ end: Int
    ) -> [YapNoteMark] {
        marks.flatMap { mark -> [YapNoteMark] in
            guard mark.style == style, mark.end > start, mark.start < end else { return [mark] }
            return [YapNoteMark(style, mark.start, start), YapNoteMark(style, end, mark.end)].filter { $0.end > $0.start }
        }
    }

    /// The styles of what is selected, or of what would be typed at a cursor.
    public static func styles(
        in text: some YapNoteCharacters, _ marks: [YapNoteMark], _ start: Int, _ end: Int
    ) -> Set<YapNoteStyle> {
        guard end <= start else {
            return Set(YapNoteStyle.allCases.filter { covers(marks, $0, start, end) })
        }
        let line = lineStart(text, start)
        return Set(marks.filter { mark in
            mark.style.isWholeLine
                ? mark.start <= line && mark.end > line
                : mark.start < start && start <= mark.end
        }.map(\.style))
    }

    /// Whole-line styles stretched over the lines they start on, and off lines they only
    /// spilled onto. A line has one of them at most, the one that starts it.
    public static func settle(_ text: some YapNoteCharacters, _ marks: [YapNoteMark]) -> [YapNoteMark] {
        let units = text.noteUnits
        let lines = marks.filter(\.style.isWholeLine)
        var settled = marks.filter { !$0.style.isWholeLine }
        guard !lines.isEmpty else { return tidy(settled, length: units.count) }
        eachLine(units) { start, end in
            guard end > start else { return }
            let first = lines
                .filter { ($0.start <= start && $0.end > start) || ($0.start >= start && $0.start < end) }
                .min { $0.start < $1.start }
            if let first { settled.append(YapNoteMark(first.style, start, end)) }
        }
        // Lines next to each other have a line break between them that neither covers.
        return tidy(settled, length: units.count)
    }

    // MARK: - Lines

    public static func lineStart(_ text: some YapNoteCharacters, _ at: Int) -> Int {
        let units = text.noteUnits
        var index = min(max(at, 0), units.count)
        while index > 0, units[index - 1] != lineBreak { index -= 1 }
        return index
    }

    public static func lineEnd(_ text: some YapNoteCharacters, _ at: Int) -> Int {
        let units = text.noteUnits
        var index = min(max(at, 0), units.count)
        while index < units.count, units[index] != lineBreak { index += 1 }
        return index
    }

    /// Every line that `from` to `to` touches, the whole of each.
    public static func eachLine(
        _ text: some YapNoteCharacters, from: Int = 0, to: Int = .max, _ action: (_ start: Int, _ end: Int) -> Void
    ) {
        for line in lines(text, from: from, to: to) { action(line.lowerBound, line.upperBound) }
    }

    static func lines(_ text: some YapNoteCharacters, from: Int = 0, to: Int = .max) -> [Range<Int>] {
        let units = text.noteUnits
        var lines: [Range<Int>] = []
        var start = lineStart(units, from)
        while true {
            let end = lineEnd(units, start)
            lines.append(start..<end)
            if end >= to || end >= units.count { return lines }
            start = end + 1
        }
    }

    public static func prefix(_ text: some YapNoteCharacters, _ lineStart: Int) -> YapNotePrefix? {
        let units = text.noteUnits
        guard lineStart + 1 < units.count else { return nil }
        let first = units[lineStart]
        if units[lineStart + 1] == space {
            switch first {
            case 0x2022: return YapNotePrefix(kind: .bullet, length: 2)
            case 0x2610: return YapNotePrefix(kind: .todo, length: 2)
            case 0x2611: return YapNotePrefix(kind: .done, length: 2)
            default: break
            }
        }
        // One to three figures, a dot and a space.
        var number = 0, digits = 0
        while digits < 3, lineStart + digits < units.count, (0x30...0x39).contains(units[lineStart + digits]) {
            number = number * 10 + Int(units[lineStart + digits] - 0x30)
            digits += 1
        }
        let dot = lineStart + digits
        guard digits > 0, dot + 1 < units.count, units[dot] == 0x2E, units[dot + 1] == space else { return nil }
        return YapNotePrefix(kind: .number, length: digits + 2, number: number)
    }

    /// The lines from `start` to `end` made into a `kind` list, or out of one if they all are.
    /// Last edit first.
    public static func setList(
        _ text: some YapNoteCharacters, _ start: Int, _ end: Int, _ kind: YapNoteList
    ) -> [YapNoteEdit] {
        let units = text.noteUnits
        let found = lines(units, from: start, to: end).map { ($0.lowerBound, prefix(units, $0.lowerBound)) }
        let isOff = found.allSatisfy { _, old in old?.kind == kind || (kind == .todo && old?.kind == .done) }
        var edits: [YapNoteEdit] = []
        for (index, (from, old)) in found.enumerated() {
            let new: String
            if isOff {
                new = ""
            } else {
                switch kind {
                case .bullet: new = bullet
                case .number: new = "\(index + 1). "
                case .todo: new = old?.kind == .done ? done : todo
                case .done: new = done
                }
            }
            let to = from + (old?.length ?? 0)
            if Array(units[from..<to]) != Array(new.utf16) { edits.append(YapNoteEdit(from, to, new)) }
        }
        return edits.reversed()
    }

    /// What follows a line break typed at `at` in a list: the next item, or, from an item with
    /// nothing in it, the way out of the list.
    public static func afterBreak(_ text: some YapNoteCharacters, _ at: Int) -> YapNoteEdit? {
        let units = text.noteUnits
        let from = lineStart(units, at)
        // The cursor was before or inside the prefix: the whole item just moves down.
        guard let prefix = prefix(units, from), at >= from + prefix.length else { return nil }
        if units[(from + prefix.length)..<at].allSatisfy(isSpace), lineEnd(units, at + 1) == at + 1 {
            return YapNoteEdit(from, at + 1, "")
        }
        switch prefix.kind {
        case .bullet: return YapNoteEdit(at + 1, at + 1, bullet)
        case .number: return YapNoteEdit(at + 1, at + 1, "\(prefix.number + 1). ")
        case .todo, .done: return YapNoteEdit(at + 1, at + 1, todo)
        }
    }

    /// Numbered items below `at` counted on from the one it is in. Last edit first.
    public static func renumber(_ text: some YapNoteCharacters, _ at: Int) -> [YapNoteEdit] {
        let units = text.noteUnits
        let from = lineStart(units, at)
        guard let first = prefix(units, from), first.kind == .number else { return [] }
        var number = first.number
        var edits: [YapNoteEdit] = []
        for line in lines(units, from: from).dropFirst() {
            guard let item = prefix(units, line.lowerBound), item.kind == .number else { break }
            number += 1
            if item.number != number {
                edits.append(YapNoteEdit(line.lowerBound, line.lowerBound + item.length, "\(number). "))
            }
        }
        return edits.reversed()
    }

    /// "- ", "[] ", "# " and the like at the start of a line, once the space is typed: what to
    /// put there, and how the line should look.
    public static func shortcut(
        _ text: some YapNoteCharacters, _ cursor: Int
    ) -> (edit: YapNoteEdit, style: YapNoteStyle?)? {
        let units = text.noteUnits
        guard cursor >= 2, cursor <= units.count, units[cursor - 1] == space else { return nil }
        let from = lineStart(units, cursor)
        guard cursor - from <= 4 else { return nil }
        switch string(units[from..<cursor]) {
        case "- ", "* ": return (YapNoteEdit(from, cursor, bullet), nil)
        case "[] ", "[ ] ": return (YapNoteEdit(from, cursor, todo), nil)
        case "# ": return (YapNoteEdit(from, cursor, ""), .title)
        case "## ": return (YapNoteEdit(from, cursor, ""), .heading)
        default: return nil
        }
    }

    // MARK: - What It Says

    /// The first words of a note, without list marks: what to call it.
    public static func title(_ text: some YapNoteCharacters) -> String {
        let units = text.noteUnits
        for line in lines(units) {
            let from = line.lowerBound + (prefix(units, line.lowerBound)?.length ?? 0)
            let words = string(units[from..<line.upperBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !words.isEmpty { return words }
        }
        return ""
    }

    /// How many boxes are ticked, of how many. `nil` without any.
    public static func progress(_ text: some YapNoteCharacters) -> (done: Int, all: Int)? {
        let units = text.noteUnits
        let boxes = lines(units).compactMap { prefix(units, $0.lowerBound)?.kind }.filter(\.isBox)
        return boxes.isEmpty ? nil : (boxes.filter { $0 == .done }.count, boxes.count)
    }

    /// The note cut up wherever its look changes, in order and without gaps.
    ///
    /// - Parameter isTitled: its first line is the title. The break that ends it is as tall as
    ///   one, so the line is there before anything is written on it.
    public static func runs(
        _ text: some YapNoteCharacters, _ marks: [YapNoteMark], isTitled: Bool = false
    ) -> [YapNoteRun] {
        let units = text.noteUnits
        guard !units.isEmpty else { return [] }
        var marks = tidy(marks, length: units.count)
        if isTitled, let end = units.firstIndex(of: lineBreak) { marks.append(YapNoteMark(.title, end, end + 1)) }
        var parts: [(range: Range<Int>, part: YapNoteRun.Part)] = []
        for line in lines(units) {
            guard let prefix = prefix(units, line.lowerBound) else { continue }
            let after = line.lowerBound + prefix.length
            parts.append((line.lowerBound..<after, prefix.kind.isBox ? .box(done: prefix.kind == .done) : .marker))
            if prefix.kind == .done, line.upperBound > after { parts.append((after..<line.upperBound, .doneText)) }
        }
        var cuts: Set<Int> = [0, units.count]
        for mark in marks { cuts.formUnion([mark.start, mark.end]) }
        for part in parts { cuts.formUnion([part.range.lowerBound, part.range.upperBound]) }
        let places = cuts.sorted()

        // Both lists are walked along with the cuts: a long note is painted at every letter.
        var runs: [YapNoteRun] = []
        var next = 0, nextPart = 0
        var open: [YapNoteMark] = []
        let starts = marks.sorted { $0.start < $1.start }
        for (start, end) in zip(places, places.dropFirst()) {
            open.removeAll { $0.end <= start }
            while next < starts.count, starts[next].start <= start {
                open.append(starts[next])
                next += 1
            }
            while nextPart < parts.count, parts[nextPart].range.upperBound <= start { nextPart += 1 }
            let isInPart = nextPart < parts.count && parts[nextPart].range.contains(start)
            runs.append(YapNoteRun(
                start: start, end: end, styles: Set(open.map(\.style)), part: isInPart ? parts[nextPart].part : .text
            ))
        }
        return runs
    }

    // MARK: - Units

    static func isSpace(_ unit: UInt16) -> Bool {
        guard let scalar = Unicode.Scalar(unit) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    static func string(_ units: some Collection<UInt16>) -> String {
        String(decoding: units, as: UTF16.self)
    }
}
