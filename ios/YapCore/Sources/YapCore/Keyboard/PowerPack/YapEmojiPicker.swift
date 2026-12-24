import Foundation

// What the emoji drawer needs to know that is no drawing: what its Recent section holds, where
// every emoji of a grid with ten sections is, and where what a long press offers goes.
// `YapEmojiPickerView` draws it.

// MARK: - Skin Tones

/// The tone each emoji is shown and typed in: its own where the user picked one for it, and
/// otherwise the one they picked last.
public struct YapEmojiSkinTones: Equatable, Sendable {
    public var preferred: YapEmojiSkinTone
    /// By the emoji without a tone.
    public var own: [String: YapEmojiSkinTone]

    public init(preferred: YapEmojiSkinTone = .standard, own: [String: YapEmojiSkinTone] = [:]) {
        self.preferred = preferred
        self.own = own
    }

    public func tone(for emoji: YapEmoji) -> YapEmojiSkinTone { own[emoji.character] ?? preferred }

    public func text(for emoji: YapEmoji) -> String {
        emoji.supportsSkinTones ? emoji.applying(tone(for: emoji)) : emoji.character
    }
}

// MARK: - The Recent Section

/// What the Recent section shows: the pins, what was picked last and what is used most, or what
/// everyone gets. It stays as it is while it is looked at, whatever is picked from it, so that no
/// emoji moves from under a finger.
public struct YapEmojiShelf: Equatable, Sendable {
    /// Five rows and a bit of an iPhone.
    public static let limit = 48

    public internal(set) var emoji: [YapEmoji] = []
    /// The user's own, and not what everyone gets.
    public internal(set) var isOwn = false

    public init() {}

    public var title: String { isOwn ? YapEmojiCategory.recents.title : "Suggested" }
}

// MARK: - The Grid

/// Where everything in the grid is. All sections are one long page, and all of it is worked out
/// from how many there are in each, so that 1,900 emoji cost no more than the ones on screen.
public struct YapEmojiGridMetrics: Equatable, Sendable {
    public static let margin: CGFloat = 6

    /// How many there are in each section.
    public let counts: [Int]
    public let columns: Int
    /// How high a row is, and about how wide a column.
    public let side: CGFloat
    public let headerHeight: CGFloat
    public let width: CGFloat
    /// Where each section starts, and where the last one ends.
    private let tops: [CGFloat]

    public init(counts: [Int], width: CGFloat, side: CGFloat, headerHeight: CGFloat) {
        let room = max(width - 2 * Self.margin, 0)
        self.counts = counts
        self.width = width
        self.side = max(side, 1)
        self.headerHeight = headerHeight
        // As many as fit at about this size, and the row filled to both ends.
        let columns = max(Int(room / self.side), 1)
        self.columns = columns
        var tops: [CGFloat] = [0]
        for count in counts {
            tops.append(tops[tops.count - 1] + headerHeight + CGFloat((count + columns - 1) / columns) * self.side)
        }
        self.tops = tops
    }

    public var contentHeight: CGFloat { tops[tops.count - 1] }

    public func header(of section: Int) -> CGRect {
        guard counts.indices.contains(section) else { return .zero }
        return CGRect(x: 0, y: tops[section], width: width, height: headerHeight)
    }

    public func frame(of item: Int, in section: Int) -> CGRect {
        guard counts.indices.contains(section) else { return .zero }
        let column = item % columns, step = (width - 2 * Self.margin) / CGFloat(columns)
        // On whole points: an emoji between two pixels is not sharp.
        let left = (Self.margin + step * CGFloat(column)).rounded()
        let right = (Self.margin + step * CGFloat(column + 1)).rounded()
        return CGRect(
            x: left, y: tops[section] + headerHeight + CGFloat(item / columns) * side, width: right - left, height: side
        )
    }

    /// The sections any part of which is between two heights.
    public func sections(from top: CGFloat, to bottom: CGFloat) -> Range<Int> {
        guard !counts.isEmpty, bottom > top, bottom > 0, top < contentHeight else { return 0..<0 }
        let first = section(at: top)
        var end = first + 1
        while end < counts.count, tops[end] < bottom { end += 1 }
        return first..<end
    }

    /// The emoji of a section in the rows any part of which is between two heights.
    public func items(in section: Int, from top: CGFloat, to bottom: CGFloat) -> Range<Int> {
        guard counts.indices.contains(section) else { return 0..<0 }
        let start = tops[section] + headerHeight, count = counts[section]
        guard bottom > max(top, start), count > 0 else { return 0..<0 }
        let first = max(Int((top - start) / side), 0) * columns
        let end = Int(((bottom - start) / side).rounded(.up)) * columns
        return first < count ? first..<min(max(end, first), count) : 0..<0
    }

    /// The section that is at a height of the page.
    public func section(at height: CGFloat) -> Int {
        var section = 0
        while section + 1 < counts.count, tops[section + 1] <= height { section += 1 }
        return section
    }

    // MARK: Scrolling

    private func furthest(_ viewport: CGFloat) -> CGFloat { max(contentHeight - viewport, 0) }

    /// How far the page is scrolled with a section's header at the top, or as near to that as the
    /// end of the page lets it come.
    public func offset(of section: Int, viewport: CGFloat) -> CGFloat {
        guard counts.indices.contains(section) else { return 0 }
        return min(tops[section], furthest(viewport))
    }

    /// The section the page is scrolled to: the one at the top, and at the very end the last one,
    /// which may be too short to get there.
    public func section(scrolledTo offset: CGFloat, viewport: CGFloat) -> Int {
        guard !counts.isEmpty else { return 0 }
        let end = furthest(viewport)
        if end > 0, offset >= end - 0.5 { return counts.count - 1 }
        return section(at: offset + 0.5)
    }

    /// Where a scroll to a section begins when it is far away: a screen off at the most, on the
    /// side it comes from. What is between is not drawn only to fly past.
    public func approach(to target: CGFloat, from offset: CGFloat, viewport: CGFloat) -> CGFloat {
        let far = target - offset
        guard abs(far) > viewport, viewport > 0 else { return offset }
        return min(max(target - (far > 0 ? viewport : -viewport), 0), furthest(viewport))
    }

    /// Where a scroll that would end at a height comes to rest: with a whole row at the top, or the
    /// name of a section. No emoji is left cut in half under the bar.
    public func rest(near offset: CGFloat, viewport: CGFloat) -> CGFloat {
        let end = furthest(viewport)
        guard !counts.isEmpty, offset > 0, offset < end else { return min(max(offset, 0), end) }
        let section = section(at: offset), start = tops[section] + headerHeight
        let rows = ((offset - start) / side).rounded()
        return min(rows < 1 ? tops[section] : start + rows * side, end)
    }

    /// How far to be scrolled for what is on screen to stay where it is, once a section above it
    /// has more rows or fewer.
    public func offset(keeping offset: CGFloat, from old: YapEmojiGridMetrics, viewport: CGFloat) -> CGFloat {
        guard counts.count == old.counts.count, !counts.isEmpty else { return min(max(offset, 0), furthest(viewport)) }
        let section = old.section(at: offset + 0.5)
        return min(max(offset + tops[section] - old.tops[section], 0), furthest(viewport))
    }

    /// The same for another width, where the rows are others: the emoji at the top stays there.
    public func offset(showingTopOf offset: CGFloat, in old: YapEmojiGridMetrics, viewport: CGFloat) -> CGFloat {
        guard counts.count == old.counts.count, !counts.isEmpty, offset > 0 else { return 0 }
        let section = old.section(at: offset + 0.5)
        let row = Int((offset - old.tops[section]) / old.side)
        guard row > 0 else { return self.offset(of: section, viewport: viewport) }
        let top = tops[section] + CGFloat(row * old.columns / columns) * side
        return min(top, furthest(viewport))
    }
}

// MARK: - The Category Bar

public enum YapEmojiCategoryStrip {
    /// The place in a row of `count` as wide as each other that a finger is over. One that went
    /// past an end is still on the last one there.
    public static func place(at x: CGFloat, width: CGFloat, count: Int) -> Int {
        guard width > 0, count > 0, x.isFinite else { return 0 }
        return min(max(Int((x / width * CGFloat(count)).rounded(.down)), 0), count - 1)
    }
}

// MARK: - What a Long Press Offers

/// Where the skin tones, the name and the pin of a held emoji go: over it, and all of it inside
/// the drawer.
public enum YapEmojiPopoverLayout {
    static let gap: CGFloat = 4

    /// - Parameters:
    ///   - cell: the held emoji.
    ///   - bounds: the drawer.
    public static func frame(size: CGSize, over cell: CGRect, in bounds: CGRect) -> CGRect {
        let room = bounds.insetBy(dx: gap, dy: gap)
        let width = min(size.width, max(room.width, 0)), height = min(size.height, max(room.height, 0))
        let x = min(max(cell.midX - width / 2, room.minX), room.maxX - width)
        // Over the emoji. With no room there it is under it, and with none there either as high up
        // as it can be.
        let above = cell.minY - gap - height, below = cell.maxY + gap
        let y = above >= room.minY ? above : (below + height <= room.maxY ? below : room.minY)
        return CGRect(x: x, y: min(y, room.maxY - height), width: width, height: height)
    }
}

// MARK: - Names

extension YapEmoji {
    private static let smallWords: Set<Substring> = ["a", "an", "and", "at", "for", "in", "of", "on", "or", "the", "to", "with"]

    /// "Face with Tears of Joy": its name as a heading.
    public var title: String {
        name.split(separator: " ").enumerated().map { place, word in
            place > 0 && Self.smallWords.contains(word) ? String(word) : word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
    }
}
