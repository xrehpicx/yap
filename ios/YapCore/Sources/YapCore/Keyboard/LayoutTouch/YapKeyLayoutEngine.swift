import CoreGraphics
import Foundation

/// Lays out Yap Keyboard's deck: where each keycap is drawn, which part of the deck counts
/// as a touch on it, and where a callout or a row of alternates goes.
///
/// Everything is a pure function of the request. The touch areas tile the deck exactly:
/// the outer key of every row reaches the deck's side, the bottom row reaches its bottom,
/// and no point between keys belongs to nothing.
public enum YapKeyLayoutEngine {
    // MARK: Constants

    /// Under this height the host has no room for keys and only the accessory bar is shown.
    public static let minimumDeckHeight: CGFloat = 100
    /// Share of the wide gap beside Shift and Delete that goes to Shift and Delete. The
    /// rest goes to `Z` and `M`.
    public static let functionKeyGutterShare: CGFloat = 0.4

    public static let calloutMinimumWidth: CGFloat = 52
    public static let calloutMaximumWidth: CGFloat = 60
    public static let calloutMinimumHeight: CGFloat = 44
    public static let calloutMaximumHeight: CGFloat = 57
    /// The most a top-row bubble may be tall, so it fits over the accessory bar.
    public static let calloutTopRowMaximumHeight: CGFloat = 46
    public static let calloutCornerRadius: CGFloat = 14
    /// Space between a bubble and its keycap.
    public static let calloutKeyGap: CGFloat = 2
    /// How close a callout or a row of alternates may come to the keyboard's sides and top.
    public static let overlaySideMargin: CGFloat = 4
    public static let overlayTopMargin: CGFloat = 2

    public static let ribbonHeight: CGFloat = 48
    public static let ribbonLandscapeHeight: CGFloat = 46
    public static let ribbonCornerRadius: CGFloat = 13
    public static let ribbonKeyGap: CGFloat = 4
    public static let ribbonLetterCellRange: ClosedRange<CGFloat> = 34...40
    public static let ribbonDomainCellRange: ClosedRange<CGFloat> = 54...62
    public static let ribbonVerticalTolerance: CGFloat = 90
    public static let ribbonCancelMargin: CGFloat = 14
    /// How far a default cell's middle may be from its key's and still count as centred.
    public static let ribbonCentringTolerance: CGFloat = 0.01

    /// The letters are the user's to choose: `YapKeyboardAlphaLayout.rows`.
    static let numberRows: [[String]] = [
        ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"],
        ["-", "/", ":", ";", "(", ")", "$", "&", "@", "\""],
        [".", ",", "?", "!", "'"]
    ]
    static let symbolRows: [[String]] = [
        ["[", "]", "{", "}", "#", "%", "^", "*", "+", "="],
        ["_", "\\", "|", "~", "<", ">", "€", "£", "¥", "•"],
        [".", ",", "?", "!", "'"]
    ]
    static let keypadRows: [[String]] = [["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"]]
    static let keypadLetters: [String: String] = [
        "2": "ABC", "3": "DEF", "4": "GHI", "5": "JKL", "6": "MNO", "7": "PQRS", "8": "TUV", "9": "WXYZ"
    ]

    // MARK: Layout

    private final class LayoutCache: @unchecked Sendable {
        static let shared = LayoutCache()
        private static let maxEntries = 16

        private let lock = NSLock()
        private var entries: [YapKeyLayoutRequest: YapKeyLayoutSnapshot] = [:]
        private var order: [YapKeyLayoutRequest] = []

        func get(_ request: YapKeyLayoutRequest) -> YapKeyLayoutSnapshot? {
            lock.lock()
            defer { lock.unlock() }
            return entries[request]
        }

        func store(_ snapshot: YapKeyLayoutSnapshot, for request: YapKeyLayoutRequest) {
            lock.lock()
            defer { lock.unlock() }
            if entries[request] == nil {
                order.append(request)
                if order.count > Self.maxEntries {
                    let evicted = order.removeFirst()
                    entries[evicted] = nil
                }
            }
            entries[request] = snapshot
        }

        func purge() {
            lock.lock()
            entries.removeAll(keepingCapacity: false)
            order.removeAll(keepingCapacity: false)
            lock.unlock()
        }
    }

    /// Drops cached layout snapshots (e.g. on memory warning).
    public static func purgeLayoutCache() {
        LayoutCache.shared.purge()
    }

    public static func layout(_ request: YapKeyLayoutRequest) -> YapKeyLayoutSnapshot {
        if let cached = LayoutCache.shared.get(request) {
            return cached
        }
        let built = computeLayout(request)
        LayoutCache.shared.store(built, for: request)
        return built
    }

    private static func computeLayout(_ request: YapKeyLayoutRequest) -> YapKeyLayoutSnapshot {
        let width = max(request.availableWidth, 0)
        let layer = request.keyboardType.resolvedLayer(request.layer)
        var metrics = request.options.applied(
            to: YapKeyboardMetrics.resolve(availableWidth: width, isCompactLandscape: request.isCompactLandscape)
        )
        let isKeypad = layer == .numberPad
        let extraRows = request.options.rowsShown(isKeypad: isKeypad, isCompactLandscape: request.isCompactLandscape)
        let arc = request.options.arc(
            availableWidth: width, isCompactLandscape: request.isCompactLandscape, isKeypad: isKeypad
        )
        var sag = arc?.sag(width: width) ?? 0
        let returnKey = YapReturnKeyState(
            type: request.returnKeyType, keyboardType: request.keyboardType,
            isEnabled: request.returnKeyEnabled, compact: metrics.isCompact
        )

        let naturalHeight = Self.naturalHeight(metrics, extraRows: extraRows.count, sag: sag)
        let height = max(request.availableHeight ?? naturalHeight, 0)
        if width < 1 || height < minimumDeckHeight {
            let barHeight = min(height, metrics.accessoryBarHeight)
            return YapKeyLayoutSnapshot(
                request: request, metrics: metrics, layer: layer,
                size: CGSize(width: width, height: height),
                accessoryBarFrame: CGRect(x: 0, y: 0, width: width, height: barHeight),
                deckFrame: CGRect(x: 0, y: barHeight, width: width, height: 0),
                keys: [], returnKey: returnKey, isCollapsed: true
            )
        }
        if height < naturalHeight {
            metrics = metrics.scaledVertically(by: height / naturalHeight)
            sag *= height / naturalHeight
        }

        let frame = Frame(
            request: request, metrics: metrics, width: width, height: height, extraRows: extraRows.count, sag: sag
        )
        var keys: [YapKeySpec] = []
        for (row, extra) in extraRows.enumerated() {
            keys.append(contentsOf: resolve(extraDrafts(extra, index: row, frame: frame), row: row, frame: frame))
        }
        if request.options.isSplit(
            availableWidth: width, isCompactLandscape: request.isCompactLandscape, isKeypad: isKeypad
        ) {
            keys.append(contentsOf: splitKeys(request: request, layer: layer, frame: frame))
            keys.append(contentsOf: resolve(
                bottomRow(request: request, layer: layer, returnKey: returnKey, frame: frame),
                row: extraRows.count + 3, frame: frame
            ))
        } else {
            for (row, drafts) in rowDrafts(request: request, layer: layer, returnKey: returnKey, frame: frame).enumerated() {
                keys.append(contentsOf: resolve(
                    drafts, row: extraRows.count + row, frame: frame, bias: layer == .letters ? request.options.keySizeBias : [:]
                ))
            }
        }
        if let arc, sag > 0 {
            keys = bent(keys, along: arc, frame: frame)
        }
        return YapKeyLayoutSnapshot(
            request: request, metrics: metrics, layer: layer,
            size: CGSize(width: width, height: height),
            accessoryBarFrame: CGRect(x: 0, y: 0, width: width, height: metrics.accessoryBarHeight),
            deckFrame: CGRect(x: 0, y: metrics.accessoryBarHeight, width: width, height: height - metrics.accessoryBarHeight),
            keys: keys, returnKey: returnKey, isCollapsed: false
        )
    }

    /// The decimal separator the decimal pad should show for `locale`.
    public static func decimalSeparator(for locale: Locale) -> String {
        guard let separator = locale.decimalSeparator, !separator.isEmpty else { return "." }
        return separator
    }

    /// The height the keyboard view should ask for at this width.
    public static func preferredHeight(availableWidth: CGFloat, isCompactLandscape: Bool) -> CGFloat {
        YapKeyboardMetrics.resolve(availableWidth: availableWidth, isCompactLandscape: isCompactLandscape).naturalHeight
    }

    /// The same for a deck the user has changed: taller or shorter keys, rows over the
    /// letters, space under them, and room for the letters to bend.
    public static func preferredHeight(
        availableWidth: CGFloat, isCompactLandscape: Bool, keyboardType: YapKeyboardType = .default,
        options: YapKeyLayoutOptions
    ) -> CGFloat {
        let metrics = options.applied(
            to: YapKeyboardMetrics.resolve(availableWidth: availableWidth, isCompactLandscape: isCompactLandscape)
        )
        let isKeypad = keyboardType.isKeypad
        return naturalHeight(
            metrics,
            extraRows: options.rowsShown(isKeypad: isKeypad, isCompactLandscape: isCompactLandscape).count,
            sag: options.arc(
                availableWidth: availableWidth, isCompactLandscape: isCompactLandscape, isKeypad: isKeypad
            )?.sag(width: availableWidth) ?? 0
        )
    }

    private static func naturalHeight(_ metrics: YapKeyboardMetrics, extraRows: Int, sag: CGFloat) -> CGFloat {
        metrics.naturalHeight + sag
            + CGFloat(extraRows) * (metrics.keyHeight * YapExtraKeyRow.heightFraction + metrics.rowGap)
    }

    // MARK: Callout

    /// The bubble over a pressed key. Nil for Space, function keys, wide keys such as `.com`,
    /// the keypads, and landscape, where iOS shows none either.
    public static func calloutGeometry(for key: YapKeySpec, in snapshot: YapKeyLayoutSnapshot) -> YapCalloutGeometry? {
        guard key.role == .character, !snapshot.isLandscape, snapshot.layer != .numberPad else { return nil }
        guard let output = key.output, output.count == 1 else { return nil }
        let cap = key.visualFrame
        let isTopRow = key.row == 0

        let width = min(max(cap.width + 20, calloutMinimumWidth), calloutMaximumWidth)
        let height: CGFloat
        if isTopRow {
            // As tall as the room over the key allows, within 44 to 46 pt.
            let room = cap.minY - calloutKeyGap - overlayTopMargin
            height = min(max(room, calloutMinimumHeight), calloutTopRowMaximumHeight)
        } else {
            height = min(max(cap.height + 13, calloutMinimumHeight), calloutMaximumHeight)
        }
        // A bubble that would cross the top margin slides down over its own keycap instead.
        let y = max(cap.minY - calloutKeyGap - height, overlayTopMargin)
        let x = clampedOrigin(cap.midX - width / 2, length: width, in: snapshot)
        return YapCalloutGeometry(
            keyID: key.id,
            keyFrame: cap,
            bubbleFrame: CGRect(x: x, y: y, width: width, height: height),
            glyphPointSize: isTopRow ? 34 : 36,
            cornerRadius: calloutCornerRadius,
            isTopRow: isTopRow
        )
    }

    // MARK: Alternates

    /// The row of alternates over a long-pressed key. Nil when the key offers none.
    ///
    /// A key in the left half grows the row to its right, one in the right half to its
    /// left, with the default item centred over the key. When the side margins leave no
    /// room for that, a row of domains narrows its cells to the least their range allows,
    /// and if that is not enough, or the cells are single characters sized to their key,
    /// the default item moves along the row, the rest wrapping round to its other side.
    /// Only a row that cannot be centred at all, such as nine cells on a 320 pt deck or a
    /// key hard against the side margin, is left with its default cell off-centre.
    public static func alternateRibbonGeometry(
        for key: YapKeySpec,
        in snapshot: YapKeyLayoutSnapshot,
        shifted: Bool
    ) -> YapAlternateRibbonGeometry? {
        let source = key.alternates(shifted: shifted)
        guard key.role == .character, source.count > 1 else { return nil }
        let cap = key.visualFrame
        let expandsRight = cap.midX <= snapshot.size.width / 2
        let bounds = overlayBounds(in: snapshot)
        let available = bounds.upperBound - bounds.lowerBound
        let height = snapshot.isLandscape ? ribbonLandscapeHeight : ribbonHeight
        let y = max(cap.minY - ribbonKeyGap - height, overlayTopMargin)

        // Default item first, then the others in the order they fan away from it.
        let defaultSource = min(max(key.defaultAlternateIndex, 0), source.count - 1)
        var fan = source
        fan.remove(at: defaultSource)
        fan.insert(source[defaultSource], at: 0)

        /// The row with the default item in cell `slot`.
        func arrangement(slot: Int, narrowest: Bool) -> (items: [String], cells: [CGRect]) {
            var items = [String](repeating: "", count: fan.count)
            items[slot] = fan[0]
            let near = expandsRight ? Array((slot + 1)..<fan.count) : Array((0..<slot).reversed())
            let far = expandsRight ? Array((0..<slot).reversed()) : Array((slot + 1)..<fan.count)
            for (position, item) in zip(near + far, fan.dropFirst()) {
                items[position] = item
            }
            let widths = cellWidths(for: items, keyWidth: cap.width, available: available, narrowest: narrowest)
            let total = widths.reduce(0, +)
            let before = widths[..<slot].reduce(0, +)
            let x = max(min(cap.midX - before - widths[slot] / 2, bounds.upperBound - total), bounds.lowerBound)
            var cells: [CGRect] = []
            var cursor = x
            for cellWidth in widths {
                cells.append(CGRect(x: cursor, y: y, width: cellWidth, height: height))
                cursor += cellWidth
            }
            return (items, cells)
        }

        // The end nearest the key first, then one cell further in at a time.
        let slots = expandsRight ? Array(0..<fan.count) : Array((0..<fan.count).reversed())
        var chosen: (slot: Int, items: [String], cells: [CGRect])?
        // Centred on the key with as few items wrapped as possible: at the usual widths if
        // they fit, and for domains at the narrowest permitted before another is wrapped.
        let widthChoices = source.contains(where: YapKeyAlternates.isDomain) ? [false, true] : [false]
        centred: for slot in slots {
            for narrowest in widthChoices {
                let candidate = arrangement(slot: slot, narrowest: narrowest)
                if abs(candidate.cells[slot].midX - cap.midX) <= ribbonCentringTolerance {
                    chosen = (slot, candidate.items, candidate.cells)
                    break centred
                }
            }
        }
        // No arrangement centres it. Settle for the default cell being over the key's
        // middle, and failing that for the one that comes nearest.
        var nearest: (slot: Int, items: [String], cells: [CGRect], distance: CGFloat)?
        search: for narrowest in [false, true] where chosen == nil {
            for slot in slots {
                let candidate = arrangement(slot: slot, narrowest: narrowest)
                let cell = candidate.cells[slot]
                if cell.minX <= cap.midX, cap.midX < cell.maxX {
                    chosen = (slot, candidate.items, candidate.cells)
                    break search
                }
                let distance = abs(cell.midX - cap.midX)
                if nearest.map({ distance < $0.distance }) ?? true {
                    nearest = (slot, candidate.items, candidate.cells, distance)
                }
            }
        }
        guard let result = chosen ?? nearest.map({ ($0.slot, $0.items, $0.cells) }) else { return nil }
        let frame = CGRect(
            x: result.cells[0].minX, y: y,
            width: result.cells[result.cells.count - 1].maxX - result.cells[0].minX, height: height
        )
        return YapAlternateRibbonGeometry(
            keyID: key.id,
            keyFrame: cap,
            frame: frame,
            items: result.items,
            cellFrames: result.cells,
            defaultIndex: result.slot,
            expandsRight: expandsRight,
            cornerRadius: ribbonCornerRadius,
            verticalTolerance: ribbonVerticalTolerance,
            cancelMargin: ribbonCancelMargin
        )
    }

    /// Cell widths within the 34 to 40 pt (letters) and 54 to 62 pt (domains) ranges,
    /// narrowed toward the low end when the full row would not fit.
    static func cellWidths(
        for items: [String], keyWidth: CGFloat, available: CGFloat, narrowest: Bool = false
    ) -> [CGFloat] {
        let ranges = items.map { YapKeyAlternates.isDomain($0) ? ribbonDomainCellRange : ribbonLetterCellRange }
        if narrowest, ranges.reduce(0, { $0 + $1.lowerBound }) < available {
            return ranges.map(\.lowerBound)
        }
        let preferred = ranges.map { range -> CGFloat in
            range == ribbonDomainCellRange
                ? (range.lowerBound + range.upperBound) / 2
                : min(max(keyWidth + 4, range.lowerBound), range.upperBound)
        }
        let preferredTotal = preferred.reduce(0, +)
        guard preferredTotal > available else { return preferred }
        let minimumTotal = ranges.reduce(0) { $0 + $1.lowerBound }
        guard minimumTotal < available else {
            // Narrower than any row of this many cells can be: shrink evenly so it still fits.
            let factor = available / minimumTotal
            return ranges.map { $0.lowerBound * factor }
        }
        let blend = (available - minimumTotal) / (preferredTotal - minimumTotal)
        return zip(ranges, preferred).map { range, wanted in
            range.lowerBound + (wanted - range.lowerBound) * blend
        }
    }

    /// The horizontal span an overlay may use: 4 pt inside the keyboard, and inside the
    /// host's side insets in landscape.
    static func overlayBounds(in snapshot: YapKeyLayoutSnapshot) -> ClosedRange<CGFloat> {
        let request = snapshot.request
        let left = (snapshot.isLandscape ? max(request.safeAreaLeft, 0) : 0) + overlaySideMargin
        let right = snapshot.size.width - (snapshot.isLandscape ? max(request.safeAreaRight, 0) : 0) - overlaySideMargin
        return left...max(left, right)
    }

    private static func clampedOrigin(_ x: CGFloat, length: CGFloat, in snapshot: YapKeyLayoutSnapshot) -> CGFloat {
        let bounds = overlayBounds(in: snapshot)
        return max(min(x, bounds.upperBound - length), bounds.lowerBound)
    }

    // MARK: Rows

    /// The horizontal and vertical lines every row is placed on.
    struct Frame {
        let width: CGFloat
        let height: CGFloat
        /// The span keycaps may be drawn in.
        let contentLeft: CGFloat
        let contentRight: CGFloat
        let gutter: CGFloat
        let gap: CGFloat
        let widenedGutter: CGFloat
        /// Width of a letter key.
        let unit: CGFloat
        let keyHeight: CGFloat
        /// Rows over the letters.
        let extraRows: Int
        /// How far the letters can move up from `rowTops` to follow a thumb.
        let sag: CGFloat
        /// Top of each row's keycaps.
        let rowTops: [CGFloat]
        let rowHeights: [CGFloat]
        /// Where one row's touch area ends and the next begins; first and last are the
        /// deck's top and bottom.
        let rowBoundaries: [CGFloat]

        init(
            request: YapKeyLayoutRequest, metrics: YapKeyboardMetrics, width: CGFloat, height: CGFloat,
            extraRows: Int = 0, sag: CGFloat = 0
        ) {
            self.width = width
            self.height = height
            let insetLeft = request.isCompactLandscape ? max(request.safeAreaLeft, 0) : 0
            let insetRight = request.isCompactLandscape ? max(request.safeAreaRight, 0) : 0
            // Insets that would leave no room for keys are ignored rather than obeyed.
            let usable = width - insetLeft - insetRight
            contentLeft = usable > 200 ? insetLeft : 0
            contentRight = usable > 200 ? width - insetRight : width
            gutter = metrics.sideGutter
            gap = metrics.keyGap
            widenedGutter = metrics.widenedGutter
            unit = max((contentRight - contentLeft - 2 * gutter - 9 * gap) / 10, 1)
            keyHeight = metrics.keyHeight
            self.extraRows = extraRows
            self.sag = sag
            let deckTop = metrics.accessoryBarHeight + metrics.topReserve
            let extraHeight = metrics.keyHeight * YapExtraKeyRow.heightFraction
            let extraPitch = extraHeight + metrics.rowGap
            let letterPitch = metrics.keyHeight + metrics.rowGap
            let firstTop = deckTop + CGFloat(extraRows) * extraPitch + sag
            let extraTops: [CGFloat] = (0..<extraRows).map { deckTop + CGFloat($0) * extraPitch }
            let letterTops: [CGFloat] = (0..<4).map { firstTop + CGFloat($0) * letterPitch }
            let tops = extraTops + letterTops
            let heights = [CGFloat](repeating: extraHeight, count: extraRows)
                + [CGFloat](repeating: metrics.keyHeight, count: 4)
            rowTops = tops
            rowHeights = heights
            var boundaries: [CGFloat] = [metrics.accessoryBarHeight]
            for row in 0..<(tops.count - 1) {
                // The space the letters bend into is theirs.
                let next = row == extraRows - 1 ? tops[row + 1] - sag : tops[row + 1]
                boundaries.append((tops[row] + heights[row] + next) / 2)
            }
            boundaries.append(height)
            rowBoundaries = boundaries
        }

        var rowLeft: CGFloat { contentLeft + gutter }
        var rowRight: CGFloat { contentRight - gutter }
        var contentWidth: CGFloat { contentRight - contentLeft }

        /// Left edge of `count` unit keys centred on the deck.
        func centredStart(count: Int) -> CGFloat {
            let span = CGFloat(count) * unit + CGFloat(count - 1) * gap
            return contentLeft + (contentWidth - span) / 2
        }
    }

    /// One key before its touch area is known.
    struct Draft {
        var id: YapKeyID
        var label: String
        var shiftedLabel: String?
        var secondaryLabel: String?
        var output: String?
        var role: YapKeyRole
        var alternates: [String] = []
        var x: CGFloat
        var width: CGFloat
        var isEnabled = true
        /// Shift, Delete and the keys in their place give up most of the wide gap beside
        /// them to the letter next door.
        var yieldsGutter = false
        var action: YapKeyAction?
    }

    private static func character(
        _ output: String, x: CGFloat, width: CGFloat, id: YapKeyID? = nil, alternates: [String]? = nil
    ) -> Draft {
        let isLetter = output.count == 1 && (output.first?.isLetter ?? false)
        return Draft(
            id: id ?? .character(output),
            label: output,
            shiftedLabel: isLetter ? YapKeyAlternates.uppercased(output) : nil,
            output: output,
            role: .character,
            alternates: alternates ?? YapKeyAlternates.alternates(for: output),
            x: x,
            width: width
        )
    }

    private static func rowDrafts(
        request: YapKeyLayoutRequest, layer: YapKeyboardLayer, returnKey: YapReturnKeyState, frame: Frame
    ) -> [[Draft]] {
        switch layer {
        case .numberPad:
            return keypadDrafts(request: request, frame: frame)
        case .letters:
            let letters = request.options.alphaLayout
            return characterRows(letters.rows, thirdRowLeft: shiftDraft, frame: frame, isGrid: letters.isGrid)
                + [bottomRow(request: request, layer: layer, returnKey: returnKey, frame: frame)]
        case .numbers:
            return characterRows(numberRows, thirdRowLeft: { x, width in
                Draft(id: .symbolToggle, label: "#+=", role: .layerToggle(target: .symbols), x: x, width: width, yieldsGutter: true)
            }, frame: frame)
                + [bottomRow(request: request, layer: layer, returnKey: returnKey, frame: frame)]
        case .symbols:
            return characterRows(symbolRows, thirdRowLeft: { x, width in
                Draft(id: .symbolToggle, label: "123", role: .layerToggle(target: .numbers), x: x, width: width, yieldsGutter: true)
            }, frame: frame)
                + [bottomRow(request: request, layer: layer, returnKey: returnKey, frame: frame)]
        }
    }

    private static func shiftDraft(x: CGFloat, width: CGFloat) -> Draft {
        Draft(id: .shift, label: "shift", role: .shift, x: x, width: width, yieldsGutter: true)
    }

    /// The three rows above the bottom row. The third has a function key at each end and
    /// its characters share the span seven letters take. More than seven of them, as Dvorak
    /// has, take what narrower function keys leave.
    private static func characterRows(
        _ rows: [[String]], thirdRowLeft: (CGFloat, CGFloat) -> Draft, frame: Frame, isGrid: Bool = false
    ) -> [[Draft]] {
        let step = frame.unit + frame.gap
        let top = rows[0].enumerated().map { index, output in
            character(output, x: frame.rowLeft + CGFloat(index) * step, width: frame.unit)
        }
        let middleStart = rows[1].count == 10 ? frame.rowLeft : frame.centredStart(count: rows[1].count)
        let middle = rows[1].enumerated().map { index, output in
            character(output, x: middleStart + CGFloat(index) * step, width: frame.unit)
        }

        if isGrid || rows[2].count > 7 {
            return [top, middle, wideThirdRow(rows[2], left: thirdRowLeft, frame: frame, isGrid: isGrid)]
        }
        let lettersStart = frame.centredStart(count: 7)
        let lettersEnd = lettersStart + 7 * frame.unit + 6 * frame.gap
        let functionWidth = max(lettersStart - frame.widenedGutter - frame.rowLeft, frame.unit * 0.75)
        let count = CGFloat(rows[2].count)
        let cellWidth = (lettersEnd - lettersStart - (count - 1) * frame.gap) / count
        var third: [Draft] = [thirdRowLeft(frame.rowLeft, functionWidth)]
        for (index, output) in rows[2].enumerated() {
            third.append(character(output, x: lettersStart + CGFloat(index) * (cellWidth + frame.gap), width: cellWidth))
        }
        third.append(Draft(
            id: .delete, label: "delete", role: .delete,
            x: frame.rowRight - functionWidth, width: functionWidth, yieldsGutter: true
        ))
        return [top, middle, third]
    }

    /// A third row the usual one has no place for. On a grid Shift has the first column, the
    /// letters the next ones, and Delete the rest. Otherwise the letters share what Shift and
    /// Delete, a fifth wider than a letter, leave.
    private static func wideThirdRow(
        _ outputs: [String], left: (CGFloat, CGFloat) -> Draft, frame: Frame, isGrid: Bool
    ) -> [Draft] {
        let gap = frame.gap
        let shiftWidth = isGrid ? frame.unit : frame.unit * 1.2
        let start = frame.rowLeft + shiftWidth + gap
        let count = CGFloat(outputs.count)
        let cell = isGrid
            ? frame.unit
            : max((frame.rowRight - shiftWidth - gap - start - (count - 1) * gap) / count, 1)
        var row = [left(frame.rowLeft, shiftWidth)]
        for (index, output) in outputs.enumerated() {
            row.append(character(output, x: start + CGFloat(index) * (cell + gap), width: cell))
        }
        let deleteStart = start + count * (cell + gap)
        row.append(Draft(
            id: .delete, label: "delete", role: .delete,
            x: deleteStart, width: max(frame.rowRight - deleteStart, 1), yieldsGutter: true
        ))
        return row
    }

    // MARK: Rows over the letters

    /// Keys of one width from side to side.
    private static func extraDrafts(_ row: YapExtraKeyRow, index: Int, frame: Frame) -> [Draft] {
        let keys = row.keys
        let count = CGFloat(max(keys.count, 1))
        let cell = max((frame.rowRight - frame.rowLeft - (count - 1) * frame.gap) / count, 1)
        return keys.enumerated().map { column, key in
            let x = frame.rowLeft + CGFloat(column) * (cell + frame.gap)
            switch key {
            case .text(let text):
                return character(
                    text, x: x, width: cell, id: YapKeyID("extra\(index):" + text),
                    alternates: text.count == 1 ? nil : []
                )
            case .action(let action):
                return actionDraft(action, id: "extra\(index):" + action.rawValue, x: x, width: cell)
            }
        }
    }

    private static func actionDraft(_ action: YapKeyAction, id: String, x: CGFloat, width: CGFloat) -> Draft {
        Draft(id: YapKeyID(id), label: action.label, role: .blank, x: x, width: width, action: action)
    }

    // MARK: Split deck

    /// The three rows of a split deck: five columns under each thumb and, between them, a
    /// dictation pad as tall as all three.
    private static func splitKeys(
        request: YapKeyLayoutRequest, layer: YapKeyboardLayer, frame: Frame
    ) -> [YapKeySpec] {
        let rows: [[String]]
        let columns: [Int]
        let left: Draft
        switch layer {
        case .letters, .numberPad:
            rows = request.options.alphaLayout.rows
            columns = request.options.alphaLayout.splitColumns
            left = shiftDraft(x: 0, width: 0)
        case .numbers:
            rows = numberRows
            columns = [5, 5, 3]
            left = Draft(id: .symbolToggle, label: "#+=", role: .layerToggle(target: .symbols), x: 0, width: 0, yieldsGutter: true)
        case .symbols:
            rows = symbolRows
            columns = [5, 5, 3]
            left = Draft(id: .symbolToggle, label: "123", role: .layerToggle(target: .numbers), x: 0, width: 0, yieldsGutter: true)
        }
        let delete = Draft(id: .delete, label: "delete", role: .delete, x: 0, width: 0, yieldsGutter: true)

        let gap = frame.gap
        let content = frame.rowRight - frame.rowLeft
        let padWidth = min(max(content * 0.16, 56), 140)
        let half = (content - padWidth - 2 * gap) / 2
        let padLeft = frame.rowLeft + half + gap
        let unit = max((half - 4 * gap) / 5, 1)

        /// Keys side by side in one half, centred when they do not fill it.
        func letterRow(_ outputs: ArraySlice<String>, from start: CGFloat) -> [Draft] {
            let span = CGFloat(outputs.count) * (unit + gap) - gap
            return outputs.enumerated().map { index, output in
                character(output, x: start + (half - span) / 2 + CGFloat(index) * (unit + gap), width: unit)
            }
        }
        /// The same with a function key at one end, which has what the letters leave and is
        /// never narrower than they are.
        func functionRow(_ outputs: ArraySlice<String>, function: Draft, isLeading: Bool, from start: CGFloat) -> [Draft] {
            let count = CGFloat(outputs.count)
            let cell = min(unit, (half - count * gap) / (count + 1.2))
            let functionWidth = min(half - count * (cell + gap), unit * 2.2)
            var function = function
            function.width = functionWidth
            function.x = isLeading ? start : start + half - functionWidth
            // The letters are against the pad, where the thumb is.
            let lettersStart = isLeading ? start + half - count * (cell + gap) + gap : start
            let letters = outputs.enumerated().map { index, output in
                character(output, x: lettersStart + CGFloat(index) * (cell + gap), width: cell)
            }
            return isLeading ? [function] + letters : letters + [function]
        }

        let rightStart = padLeft + padWidth + gap
        let first = frame.extraRows
        let hitLeft = padLeft - gap / 2
        let hitRight = padLeft + padWidth + gap / 2
        var keys: [YapKeySpec] = []
        for (index, outputs) in rows.enumerated() {
            let split = min(columns[index], outputs.count)
            let near = outputs[..<split], far = outputs[split...]
            let isThird = index == 2
            let leftDrafts = isThird ? functionRow(near, function: left, isLeading: true, from: frame.rowLeft)
                : letterRow(near, from: frame.rowLeft)
            let rightDrafts = isThird ? functionRow(far, function: delete, isLeading: false, from: rightStart)
                : letterRow(far, from: rightStart)
            let bias = layer == .letters ? request.options.keySizeBias : [:]
            keys += resolve(leftDrafts, row: first + index, frame: frame, bias: bias, span: 0...hitLeft)
            if index == 0 {
                let top = frame.rowTops[first], bottom = frame.rowTops[first + 2] + frame.rowHeights[first + 2]
                let hitTop = frame.rowBoundaries[first], hitBottom = frame.rowBoundaries[first + 3]
                keys.append(YapKeySpec(
                    id: .mic, label: "mic", role: .mic,
                    visualFrame: CGRect(x: padLeft, y: top, width: padWidth, height: bottom - top),
                    hitFrame: CGRect(x: hitLeft, y: hitTop, width: hitRight - hitLeft, height: hitBottom - hitTop),
                    edgeFlags: first == 0 ? .top : [], row: first, column: leftDrafts.count
                ))
            }
            keys += resolve(
                rightDrafts, row: first + index, frame: frame, bias: bias, span: hitRight...frame.width,
                firstColumn: leftDrafts.count + (index == 0 ? 1 : 0)
            )
        }
        return keys
    }

    // MARK: Thumb arc

    /// The three rows of letters moved up to where the thumb is over each of them. The keys
    /// at the ends of its reach stay where they were.
    private static func bent(_ keys: [YapKeySpec], along arc: YapThumbArcGeometry, frame: Frame) -> [YapKeySpec] {
        let first = frame.extraRows, third = first + 2
        return keys.map { key in
            guard (first...third).contains(key.row) else { return key }
            let lift = frame.sag * CGFloat(arc.lift(atX: key.visualFrame.midX, width: frame.width))
            var moved = key
            moved.visualFrame = key.visualFrame.offsetBy(dx: 0, dy: -lift)
            // The top row still reaches the top of the letters' part of the deck, and the
            // third the bottom row, whatever is between.
            let top = key.row == first ? frame.rowBoundaries[first] : key.hitFrame.minY - lift
            let bottom = key.row == third ? frame.rowBoundaries[third + 1] : key.hitFrame.maxY - lift
            moved.hitFrame = CGRect(x: key.hitFrame.minX, y: top, width: key.hitFrame.width, height: bottom - top)
            return moved
        }
    }

    private enum BottomItem {
        case flexible(Draft)
        case fixed(Draft)

        var draft: Draft {
            switch self {
            case .flexible(let draft), .fixed(let draft): return draft
            }
        }
    }

    /// `123`, then Globe and Mic when asked for, then what the field's type calls for, then
    /// Return. Space takes whatever is left.
    private static func bottomRow(
        request: YapKeyLayoutRequest, layer: YapKeyboardLayer, returnKey: YapReturnKeyState, frame: Frame
    ) -> [Draft] {
        let wide = 2.5 * frame.unit + 1.5 * frame.gap
        let small = (wide - frame.gap) / 2
        let type = request.keyboardType

        var leading: [Draft] = [Draft(
            id: .layerToggle,
            label: layer == .letters ? "123" : "ABC",
            role: .layerToggle(target: layer == .letters ? .numbers : .letters),
            x: 0, width: 0
        )]
        if request.showsGlobe {
            leading.append(Draft(id: .globe, label: "globe", role: .globe, x: 0, width: 0))
        }
        // A split deck has its dictation pad.
        let hasPad = request.options.isSplit(availableWidth: frame.width, isCompactLandscape: request.isCompactLandscape)
        if request.showsMic, type.allowsMicKey, !hasPad {
            leading.append(Draft(id: .mic, label: "mic", role: .mic, x: 0, width: 0))
        }
        func typing(_ output: String, alternates: [String]? = nil) -> Draft {
            character(output, x: 0, width: small, id: .bottomRow(output), alternates: alternates)
        }
        let space = Draft(id: .space, label: "space", output: " ", role: .space, x: 0, width: 0)
        var items: [BottomItem] = leading.map { draft in
            var sized = draft
            // `123` is the same key whatever is beside it: what Globe and Mic leave is Space's.
            // Without a Space, in a URL field, it takes what the pair would have had.
            sized.width = leading.count == 1 && !type.hasSpaceKey ? wide : small
            return .fixed(sized)
        }
        switch type {
        case .URL:
            // No Space in a URL field. A lone `.` has no domains here: `.com` is beside it.
            items += [.flexible(typing(".", alternates: [])), .flexible(typing("/")), .flexible(typing(".com"))]
        case .emailAddress:
            items += [.flexible(space), .fixed(typing("@", alternates: [])), .fixed(typing(".", alternates: YapKeyAlternates.emailDotAlternates()))]
        case .webSearch:
            items += [.flexible(space), .fixed(typing("."))]
        case .twitter:
            // Social comment fields (Instagram, X, Threads) are prose first: a single
            // letter-width `@` (with `#` on hold) and a compact Return keep Space nearly
            // full width so right-thumb space taps never land on `@`.
            var at = character("@", x: 0, width: frame.unit, id: .bottomRow("@"), alternates: ["@", "#"])
            at.yieldsGutter = true
            items += [.flexible(space), .fixed(at)]
        default:
            items += [.flexible(space)]
        }
        let returnWidth: CGFloat
        if type == .twitter {
            returnWidth = returnKey.label.count > 6
                ? 1.95 * frame.unit + 0.95 * frame.gap
                : 1.75 * frame.unit + 0.75 * frame.gap
        } else {
            returnWidth = wide
        }
        items.append(.fixed(Draft(
            id: .return, label: returnKey.label, output: "\n", role: .return,
            x: 0, width: returnWidth, isEnabled: returnKey.isEnabled
        )))

        var fixedTotal: CGFloat = 0
        var flexibleCount: CGFloat = 0
        for item in items {
            switch item {
            case .fixed(let draft): fixedTotal += draft.width
            case .flexible: flexibleCount += 1
            }
        }
        if let slots = slotsBesideSpace(
            request: request, existing: items, room: frame.rowRight - frame.rowLeft - fixedTotal, small: small, frame: frame
        ), let place = items.firstIndex(where: { $0.draft.role == .space }) {
            if let right = slots.right { items.insert(.fixed(right), at: place + 1) }
            if let left = slots.left { items.insert(.fixed(left), at: place) }
            fixedTotal += small * CGFloat((slots.left == nil ? 0 : 1) + (slots.right == nil ? 0 : 1))
        }
        let gaps = CGFloat(items.count - 1) * frame.gap
        let flexibleWidth = max((frame.rowRight - frame.rowLeft - fixedTotal - gaps) / max(flexibleCount, 1), 1)

        var drafts: [Draft] = []
        var cursor = frame.rowLeft
        for item in items {
            var draft: Draft
            switch item {
            case .fixed(let fixed): draft = fixed
            case .flexible(let flexible):
                draft = flexible
                draft.width = flexibleWidth
            }
            draft.x = cursor
            cursor += draft.width + frame.gap
            drafts.append(draft)
        }
        return drafts
    }

    /// The user's keys on either side of Space. One the row has already is left out, and so is
    /// one there is no room for: Space keeps the width of two letters.
    private static func slotsBesideSpace(
        request: YapKeyLayoutRequest, existing: [BottomItem], room: CGFloat, small: CGFloat, frame: Frame
    ) -> (left: Draft?, right: Draft?)? {
        let options = request.options
        guard options.leftOfSpace != nil || options.rightOfSpace != nil else { return nil }
        var taken = Set(existing.map(\.draft.id))
        var space = room - CGFloat(existing.count - 1) * frame.gap
        func draft(_ slot: YapBottomRowSlot?) -> Draft? {
            guard let slot else { return nil }
            let made: Draft
            if let action = slot.action {
                made = actionDraft(action, id: "bottom:" + action.rawValue, x: 0, width: small)
            } else if let output = slot.output {
                made = character(output, x: 0, width: small, id: .bottomRow(output))
            } else {
                return nil
            }
            guard space - small - frame.gap >= 2 * frame.unit, taken.insert(made.id).inserted else { return nil }
            space -= small + frame.gap
            return made
        }
        let left = draft(options.leftOfSpace)
        return (left, draft(options.rightOfSpace))
    }

    /// Digits 1 to 9 in three rows, then whatever the pad puts beside `0`, then Delete.
    private static func keypadDrafts(request: YapKeyLayoutRequest, frame: Frame) -> [[Draft]] {
        let cellWidth = (frame.rowRight - frame.rowLeft - 2 * frame.gap) / 3
        func x(_ column: Int) -> CGFloat { frame.rowLeft + CGFloat(column) * (cellWidth + frame.gap) }
        func digit(_ output: String, column: Int) -> Draft {
            var draft = character(output, x: x(column), width: cellWidth, alternates: [])
            draft.secondaryLabel = keypadLetters[output]
            return draft
        }

        var rows = keypadRows.map { row in row.enumerated().map { digit($1, column: $0) } }
        let corner: Draft
        switch request.keyboardType {
        case .decimalPad:
            let separator = request.decimalSeparator.isEmpty ? "." : request.decimalSeparator
            corner = character(separator, x: x(0), width: cellWidth, alternates: [])
        case .phonePad:
            // One key for the three dialling symbols: `+` on a tap, the others on a hold.
            var draft = character("+", x: x(0), width: cellWidth, alternates: ["+", "*", "#", ",", ";"])
            draft.label = "+*#"
            corner = draft
        default:
            corner = request.showsGlobe
                ? Draft(id: .globe, label: "globe", role: .globe, x: x(0), width: cellWidth)
                : Draft(id: .blank, label: "", role: .blank, x: x(0), width: cellWidth, isEnabled: false)
        }
        rows.append([
            corner,
            digit("0", column: 1),
            Draft(id: .delete, label: "delete", role: .delete, x: x(2), width: cellWidth)
        ])
        return rows
    }

    /// Gives every key of a row its touch area: from the deck's side to the first boundary,
    /// boundary to boundary between keys, and out to the other side.
    ///
    /// - Parameters:
    ///   - bias: how much each letter is missed: see `YapKeySizeBias`.
    ///   - span: the part of the deck these keys share. All of it unless given.
    private static func resolve(
        _ drafts: [Draft], row: Int, frame: Frame, bias: [String: Double] = [:],
        span: ClosedRange<CGFloat>? = nil, firstColumn: Int = 0
    ) -> [YapKeySpec] {
        guard !drafts.isEmpty, row < frame.rowTops.count else { return [] }
        let span = span ?? 0...frame.width
        var boundaries: [CGFloat] = [span.lowerBound]
        for index in 0..<(drafts.count - 1) {
            let left = drafts[index]
            let right = drafts[index + 1]
            let leftEdge = left.x + left.width
            let gap = right.x - leftEdge
            if left.yieldsGutter, !right.yieldsGutter {
                boundaries.append(leftEdge + gap * functionKeyGutterShare)
            } else if right.yieldsGutter, !left.yieldsGutter {
                boundaries.append(right.x - gap * functionKeyGutterShare)
            } else {
                boundaries.append(leftEdge + gap / 2)
                if !bias.isEmpty {
                    boundaries[boundaries.count - 1] += YapKeySizeBias.shift(
                        left: left.output.flatMap { bias[$0] } ?? 0, right: right.output.flatMap { bias[$0] } ?? 0, gap: gap
                    )
                }
            }
        }
        boundaries.append(span.upperBound)

        let hitTop = frame.rowBoundaries[row]
        let hitBottom = frame.rowBoundaries[row + 1]
        let lastRow = frame.rowTops.count - 1
        return drafts.enumerated().map { index, draft in
            var edges: YapKeyEdgeFlags = []
            if index == 0, span.lowerBound == 0 { edges.insert(.left) }
            if index == drafts.count - 1, span.upperBound == frame.width { edges.insert(.right) }
            if row == 0 { edges.insert(.top) }
            if row == lastRow { edges.insert(.bottom) }
            return YapKeySpec(
                id: draft.id,
                label: draft.label,
                shiftedLabel: draft.shiftedLabel,
                secondaryLabel: draft.secondaryLabel,
                output: draft.output,
                role: draft.role,
                visualFrame: CGRect(x: draft.x, y: frame.rowTops[row], width: draft.width, height: frame.rowHeights[row]),
                hitFrame: CGRect(
                    x: boundaries[index], y: hitTop,
                    width: boundaries[index + 1] - boundaries[index], height: hitBottom - hitTop
                ),
                edgeFlags: edges,
                alternates: draft.alternates,
                defaultAlternateIndex: 0,
                row: row,
                column: firstColumn + index,
                isEnabled: draft.isEnabled,
                action: draft.action
            )
        }
    }
}
