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

// MARK: - Horizontal Grid (Native iOS Emoji Layout)

/// Column-major horizontal layout across all emoji categories, matching the native iOS
/// Emoji Picker: fixed rows top-to-bottom per column, horizontal scrolling left-to-right,
/// category gaps, and sticky top-left section headers that glide with each category.
public struct YapHorizontalEmojiGridMetrics: Equatable, Sendable {
    public static let margin: CGFloat = 10
    public static let sectionGap: CGFloat = 14
    /// Horizontal breathing space between leading recent stickers and recent emojis inside `RECENT`.
    public static let stickerEmojiGap: CGFloat = 6
    /// Minimum trailing width kept for a sticky category title before it glides off with the section.
    public static let stickyTitleReserve: CGFloat = 160

    /// Total items in each section. For section 0 (`RECENT`), the first `recentStickerCount` items
    /// are 2-row recent stickers and the remaining items are `rows`-row recent emojis.
    public let counts: [Int]
    public let rows: Int
    public let columnWidth: CGFloat
    public let rowHeight: CGFloat
    public let headerHeight: CGFloat
    public let height: CGFloat
    /// Number of leading items in section 0 laid out as larger recent stickers (0 when none/locked).
    public let recentStickerCount: Int
    public let stickerRows: Int
    public let stickerColumnWidth: CGFloat
    public let stickerRowHeight: CGFloat
    /// Horizontal offset within section 0 where recent emojis begin after the recent sticker block.
    private let recentEmojiOffsetX: CGFloat
    /// Width occupied solely by section 0's leading recent stickers (excluding `stickerEmojiGap`).
    private let recentStickerSpan: CGFloat
    /// The x-origin and total horizontal width of each section's columns.
    private let lefts: [CGFloat]
    private let widths: [CGFloat]
    public let contentWidth: CGFloat

    public init(
        counts: [Int],
        height: CGFloat,
        rows: Int,
        columnWidth: CGFloat,
        headerHeight: CGFloat,
        recentStickerCount: Int = 0,
        stickerRows: Int = 2,
        stickerColumnWidth: CGFloat? = nil
    ) {
        self.counts = counts
        let safeRows = max(rows, 1)
        self.rows = safeRows
        self.columnWidth = max(columnWidth.rounded(), 1)
        self.headerHeight = max(headerHeight.rounded(), 0)
        self.height = max(height, 0)
        let gridHeight = max(self.height - self.headerHeight, 0)
        self.rowHeight = max((gridHeight / CGFloat(safeRows)).rounded(.down), 1)

        let clampedStickers = min(max(recentStickerCount, 0), counts.first ?? 0)
        let safeStickerRows = max(stickerRows, 1)
        self.recentStickerCount = clampedStickers
        self.stickerRows = safeStickerRows
        self.stickerRowHeight = max((gridHeight / CGFloat(safeStickerRows)).rounded(.down), 1)
        if let stickerColumnWidth {
            self.stickerColumnWidth = max(stickerColumnWidth.rounded(), 1)
        } else {
            let natural = min(max(self.stickerRowHeight, self.columnWidth * 1.45), self.columnWidth * 1.95)
            self.stickerColumnWidth = max(natural.rounded(), 1)
        }

        let stickerColumns = clampedStickers > 0 ? (clampedStickers + safeStickerRows - 1) / safeStickerRows : 0
        let stickerSpan = CGFloat(stickerColumns) * self.stickerColumnWidth
        self.recentStickerSpan = stickerSpan
        let recentEmojiCount = max((counts.first ?? 0) - clampedStickers, 0)
        let recentEmojiColumns = recentEmojiCount > 0 ? (recentEmojiCount + safeRows - 1) / safeRows : 0
        let recentGap = (stickerColumns > 0 && recentEmojiColumns > 0) ? Self.stickerEmojiGap : 0
        self.recentEmojiOffsetX = stickerSpan + recentGap

        var lefts: [CGFloat] = []
        var widths: [CGFloat] = []
        lefts.reserveCapacity(counts.count)
        widths.reserveCapacity(counts.count)
        var x = Self.margin
        var hadAny = false
        for (index, count) in counts.enumerated() {
            let sectionWidth: CGFloat
            if index == 0 {
                let rawWidth = stickerSpan + recentGap + CGFloat(recentEmojiColumns) * self.columnWidth
                sectionWidth = (stickerColumns > 0 || recentEmojiColumns > 0) ? max(rawWidth, 2 * self.columnWidth) : 0
            } else {
                let columns = count > 0 ? (count + safeRows - 1) / safeRows : 0
                sectionWidth = CGFloat(columns) * self.columnWidth
            }
            lefts.append(x)
            widths.append(sectionWidth)
            if sectionWidth > 0 {
                x += sectionWidth + Self.sectionGap
                hadAny = true
            }
        }
        self.lefts = lefts
        self.widths = widths
        self.contentWidth = hadAny ? max(x - Self.sectionGap + Self.margin, 0) : 0
    }

    public func columns(in section: Int) -> Int {
        guard counts.indices.contains(section), counts[section] > 0 else { return 0 }
        if section == 0, recentStickerCount > 0 {
            let stickerCols = (recentStickerCount + stickerRows - 1) / stickerRows
            let emojiCount = max(counts[0] - recentStickerCount, 0)
            let emojiCols = emojiCount > 0 ? (emojiCount + rows - 1) / rows : 0
            return stickerCols + emojiCols
        }
        return (counts[section] + rows - 1) / rows
    }

    public func sectionLeft(_ section: Int) -> CGFloat {
        guard lefts.indices.contains(section) else { return Self.margin }
        return lefts[section]
    }

    public func sectionWidth(_ section: Int) -> CGFloat {
        guard widths.indices.contains(section) else { return 0 }
        return widths[section]
    }

    /// The natural (unpinned) header frame at the top-left of `section`.
    public func header(of section: Int) -> CGRect {
        guard counts.indices.contains(section) else { return .zero }
        let width = widths[section] > 0 ? widths[section] : (section == 0 ? 120 : 0)
        guard width > 0 else { return .zero }
        return CGRect(x: lefts[section], y: 0, width: width, height: headerHeight)
    }

    /// Sticky header frame for `section` given the current horizontal scroll `offsetX` and
    /// `viewportWidth`. Pins cleanly at `offsetX + margin` while inside the section and slides
    /// off smoothly as the section ends so adjacent category headers never collide.
    public func stickyHeader(of section: Int, scrolledTo offsetX: CGFloat, viewportWidth: CGFloat) -> CGRect {
        guard counts.indices.contains(section) else { return .zero }
        let sectionStart = lefts[section]
        let sectionSpan = widths[section]
        // Never draw a header for an empty section (prevents overlapping section 1's header
        // while Recents is empty or still loading).
        guard sectionSpan > 0 else { return .zero }
        let sectionEnd = sectionStart + sectionSpan
        let maxHeaderWidth = max(viewportWidth - 2 * Self.margin, 0)
        let reserve = min(sectionSpan, min(Self.stickyTitleReserve, maxHeaderWidth))
        let pinnedX = max(sectionStart, min(offsetX + Self.margin, sectionEnd - reserve))
        let availableWidth = max(sectionEnd - pinnedX, 0)
        return CGRect(
            x: pinnedX.rounded(),
            y: 0,
            width: min(availableWidth, maxHeaderWidth).rounded(),
            height: headerHeight
        )
    }

    public func frame(of item: Int, in section: Int) -> CGRect {
        guard counts.indices.contains(section), item >= 0, item < counts[section] else { return .zero }
        if section == 0, recentStickerCount > 0 {
            if item < recentStickerCount {
                let col = item / stickerRows
                let row = item % stickerRows
                let x = (lefts[0] + CGFloat(col) * stickerColumnWidth).rounded()
                let y = (headerHeight + CGFloat(row) * stickerRowHeight).rounded()
                return CGRect(x: x, y: y, width: stickerColumnWidth, height: stickerRowHeight)
            }
            let emojiIndex = item - recentStickerCount
            let col = emojiIndex / rows
            let row = emojiIndex % rows
            let x = (lefts[0] + recentEmojiOffsetX + CGFloat(col) * columnWidth).rounded()
            let y = (headerHeight + CGFloat(row) * rowHeight).rounded()
            return CGRect(x: x, y: y, width: columnWidth, height: rowHeight)
        }
        let col = item / rows
        let row = item % rows
        let x = (lefts[section] + CGFloat(col) * columnWidth).rounded()
        let y = (headerHeight + CGFloat(row) * rowHeight).rounded()
        return CGRect(x: x, y: y, width: columnWidth, height: rowHeight)
    }

    /// Sections intersecting horizontal bounds `[left, right]`.
    public func sections(from left: CGFloat, to right: CGFloat) -> Range<Int> {
        guard !counts.isEmpty, right > left, right > 0, left < contentWidth else { return 0..<0 }
        var first = 0
        while first < counts.count, lefts[first] + widths[first] <= left { first += 1 }
        guard first < counts.count else { return 0..<0 }
        var end = first + 1
        while end < counts.count, lefts[end] < right { end += 1 }
        return first..<end
    }

    /// Items in `section` whose columns intersect horizontal bounds `[left, right]`.
    public func items(in section: Int, from left: CGFloat, to right: CGFloat) -> Range<Int> {
        guard counts.indices.contains(section), counts[section] > 0 else { return 0..<0 }
        let start = lefts[section]
        let count = counts[section]
        guard right > max(left, start) else { return 0..<0 }
        if section == 0, recentStickerCount > 0 {
            var stickerRange: Range<Int>?
            let stickerEndX = start + recentStickerSpan
            if left < stickerEndX, right > start {
                let firstCol = max(Int(((left - start) / stickerColumnWidth).rounded(.down)), 0)
                let endCol = max(Int(((min(right, stickerEndX) - start) / stickerColumnWidth).rounded(.up)), firstCol)
                let firstItem = firstCol * stickerRows
                let endItem = min(endCol * stickerRows, recentStickerCount)
                if firstItem < endItem { stickerRange = firstItem..<endItem }
            }
            var emojiRange: Range<Int>?
            let emojiCount = count - recentStickerCount
            let emojiStart = start + recentEmojiOffsetX
            if emojiCount > 0, right > max(left, emojiStart) {
                let firstCol = max(Int(((left - emojiStart) / columnWidth).rounded(.down)), 0)
                let endCol = max(Int(((right - emojiStart) / columnWidth).rounded(.up)), firstCol)
                let firstEmoji = firstCol * rows
                let endEmoji = min(endCol * rows, emojiCount)
                if firstEmoji < endEmoji {
                    emojiRange = (recentStickerCount + firstEmoji)..<(recentStickerCount + endEmoji)
                }
            }
            switch (stickerRange, emojiRange) {
            case (let s?, let e?): return s.lowerBound..<e.upperBound
            case (let s?, nil): return s
            case (nil, let e?): return e
            case (nil, nil): return 0..<0
            }
        }
        let firstCol = max(Int(((left - start) / columnWidth).rounded(.down)), 0)
        let endCol = max(Int(((right - start) / columnWidth).rounded(.up)), firstCol)
        let firstItem = firstCol * rows
        let endItem = endCol * rows
        return firstItem < count ? firstItem..<min(endItem, count) : 0..<0
    }

    /// The section at horizontal coordinate `x`.
    public func section(at x: CGFloat) -> Int {
        guard !counts.isEmpty else { return 0 }
        var current = 0
        for index in counts.indices {
            if widths[index] == 0 { continue }
            if lefts[index] <= x { current = index } else { break }
        }
        return current
    }

    // MARK: Horizontal Scrolling

    private func furthest(_ viewportWidth: CGFloat) -> CGFloat { max(contentWidth - viewportWidth, 0) }

    /// Scroll offset that aligns `section`'s leading column with the leading margin.
    public func offset(of section: Int, viewport: CGFloat) -> CGFloat {
        guard counts.indices.contains(section) else { return 0 }
        return min(max(lefts[section] - Self.margin, 0), furthest(viewport))
    }

    /// The active section for horizontal scroll `offsetX`.
    public func section(scrolledTo offsetX: CGFloat, viewport: CGFloat) -> Int {
        guard !counts.isEmpty else { return 0 }
        let end = furthest(viewport)
        if end > 0, offsetX >= end - 0.5 { return counts.count - 1 }
        return section(at: offsetX + Self.margin + 0.5)
    }

    /// Starts long category jumps at most one viewport away so offscreen cells are not built.
    public func approach(to target: CGFloat, from offsetX: CGFloat, viewport: CGFloat) -> CGFloat {
        let far = target - offsetX
        guard abs(far) > viewport, viewport > 0 else { return offsetX }
        return min(max(target - (far > 0 ? viewport : -viewport), 0), furthest(viewport))
    }

    /// Snaps a horizontal scroll deceleration onto a section start or whole column boundary.
    public func rest(near offsetX: CGFloat, viewport: CGFloat) -> CGFloat {
        let end = furthest(viewport)
        guard !counts.isEmpty, offsetX > 0, offsetX < end else { return min(max(offsetX, 0), end) }
        let sec = section(at: offsetX + Self.margin)
        let secStart = max(lefts[sec] - Self.margin, 0)
        if sec == 0, recentStickerCount > 0 {
            let hasRecentEmoji = counts[0] > recentStickerCount
            let emojiStart = secStart + recentEmojiOffsetX
            let stickerCols = (recentStickerCount + stickerRows - 1) / stickerRows
            let lastStickerCol = secStart + CGFloat(max(stickerCols - 1, 0)) * stickerColumnWidth
            func snapStickerEnd() -> CGFloat {
                if counts.count > 1 {
                    let nextStart = offset(of: 1, viewport: viewport)
                    if abs(offsetX - nextStart) < abs(offsetX - lastStickerCol) { return nextStart }
                }
                return min(max(lastStickerCol, 0), end)
            }
            if offsetX < emojiStart {
                let cols = ((offsetX - secStart) / stickerColumnWidth).rounded()
                let snapped = secStart + max(cols, 0) * stickerColumnWidth
                if snapped >= secStart + recentStickerSpan {
                    return hasRecentEmoji ? min(max(emojiStart, 0), end) : snapStickerEnd()
                }
                return min(max(snapped, 0), end)
            }
            guard hasRecentEmoji else { return snapStickerEnd() }
            let cols = ((offsetX - emojiStart) / columnWidth).rounded()
            return min(max(emojiStart + max(cols, 0) * columnWidth, 0), end)
        }
        let cols = ((offsetX - secStart) / columnWidth).rounded()
        return min(max(secStart + max(cols, 0) * columnWidth, 0), end)
    }

    /// Preserves the visible emoji position when an earlier section (Recent) changes width.
    public func offset(keeping offsetX: CGFloat, from old: YapHorizontalEmojiGridMetrics, viewport: CGFloat) -> CGFloat {
        guard counts.count == old.counts.count, !counts.isEmpty else { return min(max(offsetX, 0), furthest(viewport)) }
        if offsetX <= 0.5 { return 0 }
        let sec = old.section(at: offsetX + Self.margin + 0.5)
        if sec == 0, old.recentEmojiOffsetX != recentEmojiOffsetX,
           offsetX + Self.margin >= old.lefts[0] + old.recentEmojiOffsetX {
            return min(max(offsetX + recentEmojiOffsetX - old.recentEmojiOffsetX, 0), furthest(viewport))
        }
        return min(max(offsetX + lefts[sec] - old.lefts[sec], 0), furthest(viewport))
    }

    /// Preserves the leading emoji when the grid changes rows (portrait ↔ landscape).
    public func offset(showingStartOf offsetX: CGFloat, in old: YapHorizontalEmojiGridMetrics, viewport: CGFloat) -> CGFloat {
        guard counts.count == old.counts.count, !counts.isEmpty, offsetX > 0 else { return 0 }
        let sec = old.section(at: offsetX + Self.margin + 0.5)
        if sec == 0, recentStickerCount > 0 || old.recentStickerCount > 0 {
            let oldEmojiLeft = old.lefts[0] + old.recentEmojiOffsetX
            if offsetX + Self.margin < oldEmojiLeft, old.recentStickerCount > 0 {
                guard recentStickerCount > 0 else { return self.offset(of: 0, viewport: viewport) }
                let oldCol = max(Int(((offsetX + Self.margin - old.lefts[0]) / old.stickerColumnWidth).rounded(.down)), 0)
                let firstSticker = min(oldCol * old.stickerRows, recentStickerCount - 1)
                let newCol = firstSticker / stickerRows
                let target = max(lefts[0] - Self.margin, 0) + CGFloat(newCol) * stickerColumnWidth
                return min(target, furthest(viewport))
            }
            let oldCol = max(Int(((offsetX + Self.margin - oldEmojiLeft) / old.columnWidth).rounded(.down)), 0)
            let firstEmoji = oldCol * old.rows
            let newCol = firstEmoji / rows
            let target = max(lefts[0] - Self.margin, 0) + recentEmojiOffsetX + CGFloat(newCol) * columnWidth
            return min(target, furthest(viewport))
        }
        let oldCol = max(Int(((offsetX + Self.margin - old.lefts[sec]) / old.columnWidth).rounded(.down)), 0)
        guard oldCol > 0 else { return self.offset(of: sec, viewport: viewport) }
        let firstItem = oldCol * old.rows
        let newCol = firstItem / rows
        let target = max(lefts[sec] - Self.margin, 0) + CGFloat(newCol) * columnWidth
        return min(target, furthest(viewport))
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
