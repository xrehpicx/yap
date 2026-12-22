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

    static let letterRows: [[String]] = [
        ["q", "w", "e", "r", "t", "y", "u", "i", "o", "p"],
        ["a", "s", "d", "f", "g", "h", "j", "k", "l"],
        ["z", "x", "c", "v", "b", "n", "m"]
    ]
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
        var metrics = YapKeyboardMetrics.resolve(availableWidth: width, isCompactLandscape: request.isCompactLandscape)
        let returnKey = YapReturnKeyState(
            type: request.returnKeyType, keyboardType: request.keyboardType,
            isEnabled: request.returnKeyEnabled, compact: metrics.isCompact
        )

        let naturalHeight = metrics.naturalHeight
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
        }

        let frame = Frame(request: request, metrics: metrics, width: width, height: height)
        var keys: [YapKeySpec] = []
        for (row, drafts) in rowDrafts(request: request, layer: layer, returnKey: returnKey, frame: frame).enumerated() {
            keys.append(contentsOf: resolve(drafts, row: row, frame: frame))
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
        /// Top of each row's keycaps.
        let rowTops: [CGFloat]
        /// Where one row's touch area ends and the next begins; first and last are the
        /// deck's top and bottom.
        let rowBoundaries: [CGFloat]

        init(request: YapKeyLayoutRequest, metrics: YapKeyboardMetrics, width: CGFloat, height: CGFloat) {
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
            let firstTop = metrics.accessoryBarHeight + metrics.topReserve
            let tops = (0..<4).map { firstTop + CGFloat($0) * (metrics.keyHeight + metrics.rowGap) }
            rowTops = tops
            var boundaries: [CGFloat] = [metrics.accessoryBarHeight]
            for row in 0..<3 {
                boundaries.append((tops[row] + metrics.keyHeight + tops[row + 1]) / 2)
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
            return characterRows(letterRows, thirdRowLeft: shiftDraft, frame: frame)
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
    /// its characters share the span seven letters take.
    private static func characterRows(
        _ rows: [[String]], thirdRowLeft: (CGFloat, CGFloat) -> Draft, frame: Frame
    ) -> [[Draft]] {
        let step = frame.unit + frame.gap
        let top = rows[0].enumerated().map { index, output in
            character(output, x: frame.rowLeft + CGFloat(index) * step, width: frame.unit)
        }
        let middleStart = rows[1].count == 10 ? frame.rowLeft : frame.centredStart(count: rows[1].count)
        let middle = rows[1].enumerated().map { index, output in
            character(output, x: middleStart + CGFloat(index) * step, width: frame.unit)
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

    private enum BottomItem {
        case flexible(Draft)
        case fixed(Draft)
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
        if request.showsMic, type.allowsMicKey {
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
            items += [.flexible(space), .fixed(typing("@", alternates: [])), .fixed(typing("#", alternates: []))]
        default:
            items += [.flexible(space)]
        }
        items.append(.fixed(Draft(
            id: .return, label: returnKey.label, output: "\n", role: .return,
            x: 0, width: wide, isEnabled: returnKey.isEnabled
        )))

        var fixedTotal: CGFloat = 0
        var flexibleCount: CGFloat = 0
        for item in items {
            switch item {
            case .fixed(let draft): fixedTotal += draft.width
            case .flexible: flexibleCount += 1
            }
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
    private static func resolve(_ drafts: [Draft], row: Int, frame: Frame) -> [YapKeySpec] {
        guard !drafts.isEmpty, row < frame.rowTops.count else { return [] }
        var boundaries: [CGFloat] = [0]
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
            }
        }
        boundaries.append(frame.width)

        let hitTop = frame.rowBoundaries[row]
        let hitBottom = frame.rowBoundaries[row + 1]
        let lastRow = frame.rowTops.count - 1
        return drafts.enumerated().map { index, draft in
            var edges: YapKeyEdgeFlags = []
            if index == 0 { edges.insert(.left) }
            if index == drafts.count - 1 { edges.insert(.right) }
            if row == 0 { edges.insert(.top) }
            if row == lastRow { edges.insert(.bottom) }
            return YapKeySpec(
                id: draft.id,
                label: draft.label,
                shiftedLabel: draft.shiftedLabel,
                secondaryLabel: draft.secondaryLabel,
                output: draft.output,
                role: draft.role,
                visualFrame: CGRect(x: draft.x, y: frame.rowTops[row], width: draft.width, height: frame.keyHeight),
                hitFrame: CGRect(
                    x: boundaries[index], y: hitTop,
                    width: boundaries[index + 1] - boundaries[index], height: hitBottom - hitTop
                ),
                edgeFlags: edges,
                alternates: draft.alternates,
                defaultAlternateIndex: 0,
                row: row,
                column: index,
                isEnabled: draft.isEnabled
            )
        }
    }
}
