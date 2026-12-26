import UIKit
import YapCore

// The emoji drawer: every emoji there is on one long page, and a tab for each category. The way to
// look for one is on the keyboard's bar, over it: `YapEmojiTopBar`. `YapKeyboardDrawerModel` knows
// what the user's own are and what Privacy Lock takes away; `YapEmojiGridMetrics` knows where
// everything is.
//
// It is all UIKit. The cells are used again as the page scrolls, and nothing is held for an emoji
// that is not on screen.

struct YapEmojiPickerLook: Equatable {
    var label: UIColor
    var secondaryLabel: UIColor
    /// Behind the tab that is on, and under a touched emoji.
    var plate: UIColor
    var plateLabel: UIColor
    /// Behind what a long press offers. Solid: the emoji under it must not show through.
    var panel: UIColor
    var accent: UIColor
}

// MARK: - The Grid

/// Column-major horizontal layout matching the native iOS Emoji Picker, with sticky section
/// headers. Computes attributes lazily from `YapHorizontalEmojiGridMetrics`.
final class YapEmojiGridLayout: UICollectionViewLayout {
    private var metrics: YapHorizontalEmojiGridMetrics? { (collectionView as? YapEmojiGrid)?.metrics }

    override var collectionViewContentSize: CGSize {
        metrics.map { CGSize(width: $0.contentWidth, height: $0.height) } ?? .zero
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard let metrics, let collectionView else { return [] }
        let offsetX = collectionView.contentOffset.x
        let viewport = collectionView.bounds.width
        var found: [UICollectionViewLayoutAttributes] = []
        for section in metrics.sections(from: rect.minX, to: rect.maxX) {
            for item in metrics.items(in: section, from: rect.minX, to: rect.maxX) {
                if let attributes = layoutAttributesForItem(at: IndexPath(item: item, section: section)) {
                    found.append(attributes)
                }
            }
            let headerFrame = metrics.stickyHeader(of: section, scrolledTo: offsetX, viewportWidth: viewport)
            if !headerFrame.isEmpty, headerFrame.intersects(rect),
               let header = layoutAttributesForSupplementaryView(
                   ofKind: UICollectionView.elementKindSectionHeader,
                   at: IndexPath(item: 0, section: section)
               ) {
                found.append(header)
            }
        }
        return found
    }

    override func layoutAttributesForItem(at path: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard let metrics else { return nil }
        let attributes = UICollectionViewLayoutAttributes(forCellWith: path)
        attributes.frame = metrics.frame(of: path.item, in: path.section)
        return attributes
    }

    override func layoutAttributesForSupplementaryView(
        ofKind kind: String, at path: IndexPath
    ) -> UICollectionViewLayoutAttributes? {
        guard let metrics, let collectionView else { return nil }
        let attributes = UICollectionViewLayoutAttributes(forSupplementaryViewOfKind: kind, with: path)
        attributes.frame = metrics.stickyHeader(
            of: path.section,
            scrolledTo: collectionView.contentOffset.x,
            viewportWidth: collectionView.bounds.width
        )
        attributes.zIndex = 2
        return attributes
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool { true }

    override func invalidationContext(forBoundsChange newBounds: CGRect) -> UICollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(forBoundsChange: newBounds)
        guard let collectionView, let metrics, newBounds.size == collectionView.bounds.size else { return context }
        let visible = metrics.sections(from: newBounds.minX, to: newBounds.maxX)
        let paths = visible.map { IndexPath(item: 0, section: $0) }
        if !paths.isEmpty {
            context.invalidateSupplementaryElements(ofKind: UICollectionView.elementKindSectionHeader, at: paths)
        }
        return context
    }
}

/// The name of a section, pinned cleanly at the top-left of its horizontal block.
final class YapEmojiHeaderView: UICollectionReusableView {
    static let reuseID = "header"
    let label = UILabel()
    var inset: CGFloat = 0 { didSet { if inset != oldValue { setNeedsLayout() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        isAccessibilityElement = true
        accessibilityTraits = .header
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.inset(by: UIEdgeInsets(top: 4, left: inset, bottom: 2, right: 4))
    }

    func show(_ title: String, color: UIColor) {
        label.text = title.uppercased()
        label.textColor = color
        accessibilityLabel = title
    }
}

/// Borderless sticker cell shown inside the Emoji picker's `RECENT` section, matching iOS.
final class YapRecentStickerCell: UICollectionViewCell {
    static let reuseID = "recentSticker"

    private let imageView = UIImageView()
    private let pill = UIView()
    private let textLabel = UILabel()
    private(set) var stickerID: UUID?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear

        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = false
        imageView.layer.shadowColor = UIColor.black.cgColor
        imageView.layer.shadowOpacity = 0.16
        imageView.layer.shadowRadius = 2.5
        imageView.layer.shadowOffset = CGSize(width: 0, height: 1.5)
        contentView.addSubview(imageView)

        pill.layer.cornerRadius = 13
        pill.layer.cornerCurve = .continuous
        pill.layer.borderWidth = 0.75
        pill.layer.shadowColor = UIColor.black.cgColor
        pill.layer.shadowOpacity = 0.1
        pill.layer.shadowRadius = 2
        pill.layer.shadowOffset = CGSize(width: 0, height: 1)
        pill.isHidden = true
        contentView.addSubview(pill)

        textLabel.font = .systemFont(ofSize: 12, weight: .medium)
        textLabel.textAlignment = .center
        textLabel.numberOfLines = 3
        textLabel.adjustsFontSizeToFitWidth = true
        textLabel.minimumScaleFactor = 0.7
        pill.addSubview(textLabel)

        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = contentView.bounds.insetBy(dx: 5, dy: 5)
        pill.frame = contentView.bounds.insetBy(dx: 5, dy: 8)
        textLabel.frame = pill.bounds.insetBy(dx: 6, dy: 4)
    }

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { animatePress() } }
    }

    private func animatePress() {
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        if isHighlighted {
            contentView.transform = CGAffineTransform(scaleX: 0.9, y: 0.9)
            return
        }
        UIView.animate(
            withDuration: 0.18, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState, .curveEaseOut]
        ) {
            self.contentView.transform = .identity
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        stickerID = nil
        contentView.layer.removeAllAnimations()
        contentView.transform = .identity
        imageView.image = nil
        imageView.isHidden = false
        pill.isHidden = true
        textLabel.text = nil
    }

    func show(_ sticker: YapCustomSticker, image: UIImage?, look: YapEmojiPickerLook) {
        stickerID = sticker.id
        if let text = sticker.text {
            imageView.isHidden = true
            imageView.image = nil
            pill.isHidden = false
            pill.backgroundColor = look.plate
            pill.layer.borderColor = look.secondaryLabel.withAlphaComponent(0.18).cgColor
            textLabel.textColor = look.label
            textLabel.text = text
        } else {
            pill.isHidden = true
            imageView.isHidden = false
            imageView.image = image
        }
        accessibilityLabel = sticker.label.isEmpty ? (sticker.text ?? "Picture sticker") : sticker.label
        accessibilityHint = sticker.isImage ? "Copies it, to paste in the message" : "Types it"
    }

    func applyImage(_ image: UIImage?, for id: UUID) {
        guard stickerID == id, !imageView.isHidden else { return }
        imageView.image = image
    }
}

/// Every emoji, in ten horizontal column-major sections matching the native iOS Emoji Picker.
@MainActor
final class YapEmojiGrid: UICollectionView, UICollectionViewDataSource, UICollectionViewDelegate {
    static let categories = YapEmojiCategory.allCases

    /// Four rows in portrait (larger, airier glyphs like iOS) and three in landscape.
    static func rows(isCompact: Bool) -> Int { isCompact ? 3 : 4 }
    static func columnWidth(isCompact: Bool) -> CGFloat { isCompact ? 40 : 44 }
    static let headerHeight: CGFloat = 22

    var onPick: ((YapEmoji) -> Void)?
    /// User tapped a recent sticker directly inside the `RECENT` section.
    var onPickSticker: ((YapCustomSticker) -> Void)?
    /// Returns a cached thumbnail immediately or kicks off async decoding and calls back on MainActor.
    var loadStickerThumbnail: ((YapCustomSticker, @escaping @MainActor (UIImage?) -> Void) -> UIImage?)?
    /// Whether the finger that is down is there to pick one.
    var mayPick: (() -> Bool)?
    /// The user scrolled to another section.
    var onSection: ((YapEmojiCategory) -> Void)?
    var onDrag: (() -> Void)?
    /// VoiceOver asked for what a long press offers.
    var onHold: ((IndexPath) -> Bool)?

    private(set) var metrics = YapHorizontalEmojiGridMetrics(
        counts: [], height: 0, rows: YapEmojiGrid.rows(isCompact: false),
        columnWidth: YapEmojiGrid.columnWidth(isCompact: false), headerHeight: YapEmojiGrid.headerHeight
    )
    private(set) var shelf = YapEmojiShelf()
    private(set) var recentStickers: [YapCustomSticker] = []
    private var tones = YapEmojiSkinTones()
    private var pinned: Set<String> = []
    private var look: YapEmojiPickerLook?
    private var isCompact = false
    /// A section to go to once there is a page to go there on.
    private var awaited: YapEmojiCategory?
    /// The page moves because it was told to, and says nothing of the sections it passes.
    private var isJumping = false
    /// A new order for the Recent section, which is still seen on its way out.
    private var nextRecents: (shelf: YapEmojiShelf, stickers: [YapCustomSticker])?

    init() {
        super.init(frame: .zero, collectionViewLayout: YapEmojiGridLayout())
        backgroundColor = .clear
        yapHideScrollEdgeEffects()
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        alwaysBounceHorizontal = true
        alwaysBounceVertical = false
        isPrefetchingEnabled = false
        scrollsToTop = false
        // An emoji shows that it is touched the moment it is, and not once this is no scroll.
        delaysContentTouches = false
        contentInsetAdjustmentBehavior = .never
        register(YapEmojiCell.self, forCellWithReuseIdentifier: YapEmojiCell.reuseID)
        register(YapRecentStickerCell.self, forCellWithReuseIdentifier: YapRecentStickerCell.reuseID)
        register(
            YapEmojiHeaderView.self, forSupplementaryViewOfKind: Self.elementKindSectionHeader,
            withReuseIdentifier: YapEmojiHeaderView.reuseID
        )
        dataSource = self
        delegate = self
        accessibilityIdentifier = "yap_keyboard_emoji_grid"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var pointSize: CGFloat {
        let cell = min(metrics.columnWidth, max(metrics.rowHeight, 34))
        return (cell * (isCompact ? 0.74 : 0.78)).rounded()
    }

    func sticker(at path: IndexPath) -> YapCustomSticker? {
        guard path.section == 0, recentStickers.indices.contains(path.item) else { return nil }
        return recentStickers[path.item]
    }

    func emoji(at path: IndexPath) -> YapEmoji? {
        guard Self.categories.indices.contains(path.section) else { return nil }
        if path.section == 0 {
            let emojiIndex = path.item - recentStickers.count
            return shelf.emoji.indices.contains(emojiIndex) ? shelf.emoji[emojiIndex] : nil
        }
        return YapEmojiCatalog.shared.emoji(at: path.item, in: Self.categories[path.section])
    }

    private func count(in section: Int) -> Int {
        section == 0
            ? recentStickers.count + shelf.emoji.count
            : YapEmojiCatalog.shared.count(in: Self.categories[section])
    }

    private func measured() -> YapHorizontalEmojiGridMetrics {
        YapHorizontalEmojiGridMetrics(
            counts: Self.categories.indices.map(count),
            height: bounds.height,
            rows: Self.rows(isCompact: isCompact),
            columnWidth: Self.columnWidth(isCompact: isCompact),
            headerHeight: Self.headerHeight,
            recentStickerCount: recentStickers.count
        )
    }

    // MARK: What it is told

    func show(tones: YapEmojiSkinTones, pinned: Set<String>, look: YapEmojiPickerLook, isCompact: Bool) {
        let isAnother = tones != self.tones || pinned != self.pinned || look != self.look
        let compactChanged = isCompact != self.isCompact
        (self.tones, self.pinned, self.look, self.isCompact) = (tones, pinned, look, isCompact)
        if compactChanged {
            measureAgain()
            setNeedsLayout()
        }
        if isAnother { drawAgain() }
    }

    /// The Recent section has something else in it. Whatever is on screen of the others stays where
    /// it is.
    ///
    /// - Parameter isLater: once the page has arrived where it is on its way to.
    func show(_ shelf: YapEmojiShelf, recentStickers: [YapCustomSticker] = [], isLater: Bool = false) {
        if isLater {
            nextRecents = (shelf, recentStickers)
            return
        }
        nextRecents = nil
        guard shelf != self.shelf || recentStickers != self.recentStickers else { return }
        let old = metrics, offset = contentOffset.x
        let isSameShape = shelf.emoji.count == self.shelf.emoji.count
            && recentStickers.count == self.recentStickers.count
        self.shelf = shelf
        self.recentStickers = recentStickers
        guard bounds.width > 0, bounds.height > 0, old.height > 0, window != nil else {
            metrics = measured()
            return reloadData()
        }
        if isSameShape { return drawAgain() }
        metrics = measured()
        silently {
            UIView.performWithoutAnimation {
                collectionViewLayout.invalidateLayout()
                reloadSections([0])
                layoutIfNeeded()
                let kept = metrics.offset(keeping: offset, from: old, viewport: bounds.width)
                if contentOffset.x != kept { contentOffset.x = kept }
                layoutIfNeeded()
            }
        }
        // What it showed may not be seen any more, not even in a cell nobody uses just now.
        if !shelf.isOwn { drawAgain() }
    }

    func jump(to category: YapEmojiCategory, isAnimated: Bool) {
        guard bounds.width > 0, bounds.height > 0, let section = Self.categories.firstIndex(of: category) else {
            awaited = category
            return
        }
        awaited = nil
        layoutIfNeeded()
        let target = metrics.offset(of: section, viewport: bounds.width)
        let isAnimated = isAnimated && window != nil && !UIAccessibility.isReduceMotionEnabled
        isJumping = true
        let start = isAnimated ? metrics.approach(to: target, from: contentOffset.x, viewport: bounds.width) : target
        // Also where it is there already: a page that still runs on stops.
        setContentOffset(CGPoint(x: start, y: 0), animated: false)
        if abs(target - start) > 0.5 {
            setContentOffset(CGPoint(x: target, y: 0), animated: true)
        } else {
            arrived()
        }
    }

    /// On its way from the Recent section to another, with some of it still on screen.
    var isLeavingRecents: Bool {
        isJumping && contentOffset.x < max(metrics.sectionLeft(1) - YapHorizontalEmojiGridMetrics.margin, 0)
    }

    private func arrived() {
        isJumping = false
        if let nextRecents { show(nextRecents.shelf, recentStickers: nextRecents.stickers) }
    }

    private func silently(_ work: () -> Void) {
        let was = isJumping
        isJumping = true
        work()
        isJumping = was
    }

    // MARK: Layout

    /// Takes another place in the drawer, preserving the current horizontal section.
    func place(at frame: CGRect) {
        let offset = contentOffset.x
        silently {
            self.frame = frame
            if contentOffset.x != offset { contentOffset.x = offset }
            layoutIfNeeded()
        }
    }

    override func layoutSubviews() {
        if bounds.height != metrics.height || metrics.counts.isEmpty { measureAgain() }
        super.layoutSubviews()
        if let awaited, bounds.width > 0, bounds.height > 0 { jump(to: awaited, isAnimated: false) }
    }

    /// Another height or orientation: what was at the leading edge stays there.
    private func measureAgain() {
        let old = metrics
        metrics = measured()
        collectionViewLayout.invalidateLayout()
        guard old.height > 0, bounds.height > 0, bounds.width > 0 else { return }
        silently { contentOffset.x = metrics.offset(showingStartOf: contentOffset.x, in: old, viewport: bounds.width) }
        for path in indexPathsForVisibleItems { (cellForItem(at: path) as? YapEmojiCell).map { fill($0, path) } }
    }

    private func drawAgain() {
        for path in indexPathsForVisibleItems {
            if let cell = cellForItem(at: path) as? YapEmojiCell {
                fill(cell, path)
            } else if let cell = cellForItem(at: path) as? YapRecentStickerCell {
                fillSticker(cell, path)
            }
        }
        for path in indexPathsForVisibleSupplementaryElements(ofKind: Self.elementKindSectionHeader) {
            (supplementaryView(forElementKind: Self.elementKindSectionHeader, at: path) as? YapEmojiHeaderView)
                .map { fill($0, path) }
        }
    }

    // MARK: Cells

    private func fillSticker(_ cell: YapRecentStickerCell, _ path: IndexPath) {
        guard let sticker = sticker(at: path), let look else { return }
        if sticker.isImage {
            let stickerID = sticker.id
            let cached = loadStickerThumbnail?(sticker) { [weak cell] image in
                cell?.applyImage(image, for: stickerID)
            }
            cell.show(sticker, image: cached, look: look)
        } else {
            cell.show(sticker, image: nil, look: look)
        }
    }

    private func fill(_ cell: YapEmojiCell, _ path: IndexPath) {
        guard let emoji = emoji(at: path), let look else { return }
        cell.show(
            emoji, text: tones.text(for: emoji), pointSize: pointSize, plate: look.plate,
            // Only among the user's own: a dot here and there on the page would say little.
            pinColor: path.section == 0 && pinned.contains(emoji.character) ? look.accent : nil
        )
        cell.onHold = { [weak self, weak cell] in
            guard let self, let path = cell.flatMap({ self.indexPath(for: $0) }) else { return false }
            return self.onHold?(path) ?? false
        }
    }

    private func fill(_ header: YapEmojiHeaderView, _ path: IndexPath) {
        let category = Self.categories[path.section]
        header.inset = 2
        header.show(category == .recents ? shelf.title : category.title, color: look?.secondaryLabel ?? .secondaryLabel)
    }

    func numberOfSections(in view: UICollectionView) -> Int { Self.categories.count }

    func collectionView(_ view: UICollectionView, numberOfItemsInSection section: Int) -> Int { count(in: section) }

    func collectionView(_ view: UICollectionView, cellForItemAt path: IndexPath) -> UICollectionViewCell {
        if sticker(at: path) != nil {
            let cell = view.dequeueReusableCell(withReuseIdentifier: YapRecentStickerCell.reuseID, for: path)
            if let cell = cell as? YapRecentStickerCell { fillSticker(cell, path) }
            return cell
        }
        let cell = view.dequeueReusableCell(withReuseIdentifier: YapEmojiCell.reuseID, for: path)
        if let cell = cell as? YapEmojiCell { fill(cell, path) }
        return cell
    }

    func collectionView(
        _ view: UICollectionView, viewForSupplementaryElementOfKind kind: String, at path: IndexPath
    ) -> UICollectionReusableView {
        let header = view.dequeueReusableSupplementaryView(
            ofKind: kind, withReuseIdentifier: YapEmojiHeaderView.reuseID, for: path
        )
        if let header = header as? YapEmojiHeaderView { fill(header, path) }
        return header
    }

    func collectionView(_ view: UICollectionView, shouldHighlightItemAt path: IndexPath) -> Bool { mayPick?() ?? true }

    func collectionView(_ view: UICollectionView, didSelectItemAt path: IndexPath) {
        view.deselectItem(at: path, animated: false)
        if let sticker = sticker(at: path) {
            onPickSticker?(sticker)
        } else if let emoji = emoji(at: path) {
            onPick?(emoji)
        }
    }

    // MARK: Scrolling

    func scrollViewWillBeginDragging(_ scroll: UIScrollView) {
        arrived()
        onDrag?()
    }

    func scrollViewWillEndDragging(
        _ scroll: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset target: UnsafeMutablePointer<CGPoint>
    ) {
        target.pointee.x = metrics.rest(near: target.pointee.x, viewport: bounds.width)
    }

    func scrollViewDidScroll(_ scroll: UIScrollView) {
        guard !isJumping, !metrics.counts.isEmpty, bounds.width > 0 else { return }
        onSection?(Self.categories[metrics.section(scrolledTo: contentOffset.x, viewport: bounds.width)])
    }

    func scrollViewDidEndScrollingAnimation(_ scroll: UIScrollView) { arrived() }
}

// MARK: - The Category Bar

/// Native iOS-style bottom strip: optional Stickers tab followed by filled category symbols,
/// with circular active highlight and tap/scrub tracking.
@MainActor
final class YapEmojiCategoryBar: UIControl {
    enum Tab: Equatable {
        case stickers
        case category(YapEmojiCategory)

        var symbolName: String {
            switch self {
            case .stickers: return "star.square.fill"
            case .category(let category): return category.filledSymbolName
            }
        }

        var title: String {
            switch self {
            case .stickers: return "Stickers"
            case .category(let category): return category.title
            }
        }

        var accessibilityIdentifier: String {
            switch self {
            case .stickers: return "yap_keyboard_emoji_category_stickers"
            case .category(let category): return "yap_keyboard_emoji_category_\(category.rawValue)"
            }
        }
    }

    var onTap: ((YapEmojiCategory) -> Void)?
    var onScrub: ((YapEmojiCategory) -> Void)?
    var onStickers: (() -> Void)?

    private final class Icon: UIImageView {
        var onActivate: (() -> Void)?
        override func accessibilityActivate() -> Bool {
            onActivate?()
            return onActivate != nil
        }
    }

    private let plate = UIView()
    private var tabs: [Tab] = []
    private var icons: [Icon] = []
    private var look: YapEmojiPickerLook?
    /// The one the finger is on.
    private var place: Int?
    /// Smaller on the narrowest keyboards, where the symbols would touch.
    private var symbolSize: CGFloat = 14.5 {
        didSet { if symbolSize != oldValue { setSymbols() } }
    }

    var showsStickersTab = false {
        didSet {
            if showsStickersTab != oldValue {
                rebuildIcons()
                setNeedsLayout()
                if bounds.width > 0 { layoutIfNeeded() }
            }
        }
    }

    var isStickersSelected = false {
        didSet { if isStickersSelected != oldValue { mark(isAnimated: true) } }
    }

    /// The section that is looked at.
    var category = YapEmojiCategory.smileys {
        didSet { if category != oldValue { mark(isAnimated: true) } }
    }

    private var activeTab: Tab {
        isStickersSelected && showsStickersTab ? .stickers : .category(category)
    }

    init() {
        super.init(frame: .zero)
        plate.isUserInteractionEnabled = false
        plate.layer.cornerCurve = .continuous
        addSubview(plate)
        rebuildIcons()
        accessibilityIdentifier = "yap_keyboard_emoji_categories"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static var stickerGlyphCache: [Int: UIImage] = [:]

    /// Renders Apple's signature peeled-corner round sticker glyph as a crisp template `UIImage`
    /// (works uniformly across iOS 17–26 without relying on version-gated SF Symbols).
    static func stickerGlyph(pointSize: CGFloat) -> UIImage {
        let side = max(Int((pointSize * 1.18).rounded()), 12)
        if let cached = stickerGlyphCache[side] { return cached }
        let dimension = CGFloat(side)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: dimension, height: dimension))
        let image = renderer.image { context in
            let cg = context.cgContext
            let inset = dimension * 0.08
            let rect = CGRect(x: inset, y: inset, width: dimension - 2 * inset, height: dimension - 2 * inset)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let r = rect.width / 2

            // Clip to the circular sticker silhouette sliced along the bottom-right 45° peel line.
            let foldClip = UIBezierPath()
            foldClip.move(to: CGPoint(x: rect.minX - 2, y: rect.minY - 2))
            foldClip.addLine(to: CGPoint(x: rect.maxX + 2, y: rect.minY - 2))
            foldClip.addLine(to: CGPoint(x: rect.maxX + 2, y: center.y + r * 0.04))
            foldClip.addLine(to: CGPoint(x: center.x + r * 0.04, y: rect.maxY + 2))
            foldClip.addLine(to: CGPoint(x: rect.minX - 2, y: rect.maxY + 2))
            foldClip.close()

            cg.saveGState()
            foldClip.addClip()
            UIColor.black.setFill()
            UIBezierPath(ovalIn: rect).fill()

            // Peeled-up corner flap tucked along the bottom-right diagonal, separated by a clear crease.
            let flapInset = r * 0.06
            let flapTop = center.y + flapInset
            let flapLeft = center.x + flapInset
            let cornerRadius = r * 0.34
            let flap = UIBezierPath()
            flap.move(to: CGPoint(x: rect.maxX, y: flapTop))
            flap.addLine(to: CGPoint(x: flapLeft + cornerRadius, y: flapTop))
            flap.addQuadCurve(
                to: CGPoint(x: flapLeft, y: flapTop + cornerRadius),
                controlPoint: CGPoint(x: flapLeft, y: flapTop)
            )
            flap.addLine(to: CGPoint(x: flapLeft, y: rect.maxY))
            flap.addLine(to: CGPoint(x: rect.maxX, y: flapTop))
            flap.close()

            cg.setBlendMode(.clear)
            flap.lineWidth = max(dimension * 0.14, 1.8)
            flap.lineJoinStyle = .round
            flap.stroke()

            cg.setBlendMode(.normal)
            UIColor.black.setFill()
            flap.fill()
            cg.restoreGState()
        }.withRenderingMode(.alwaysTemplate)
        stickerGlyphCache[side] = image
        return image
    }

    private func rebuildIcons() {
        for icon in icons { icon.removeFromSuperview() }
        var nextTabs: [Tab] = []
        if showsStickersTab { nextTabs.append(.stickers) }
        nextTabs.append(contentsOf: YapEmojiGrid.categories.map { .category($0) })
        tabs = nextTabs
        icons = nextTabs.map { tab in
            let image: UIImage? = tab == .stickers
                ? Self.stickerGlyph(pointSize: symbolSize)
                : UIImage(systemName: tab.symbolName)
            let icon = Icon(image: image)
            icon.contentMode = .center
            icon.isAccessibilityElement = true
            icon.accessibilityLabel = tab.title
            icon.accessibilityIdentifier = tab.accessibilityIdentifier
            icon.onActivate = { [weak self] in self?.activate(tab, isScrub: false) }
            addSubview(icon)
            return icon
        }
        setSymbols()
        mark(isAnimated: false)
    }

    private func activate(_ tab: Tab, isScrub: Bool) {
        switch tab {
        case .stickers:
            onStickers?()
        case .category(let category):
            if isScrub { onScrub?(category) } else { onTap?(category) }
        }
    }

    func show(_ look: YapEmojiPickerLook) {
        guard look != self.look else { return }
        self.look = look
        plate.backgroundColor = look.plate
        mark(isAnimated: false)
    }

    private func setSymbols() {
        let size = UIImage.SymbolConfiguration(pointSize: symbolSize, weight: .medium)
        for (icon, tab) in zip(icons, tabs) {
            if tab == .stickers {
                icon.image = Self.stickerGlyph(pointSize: symbolSize)
            } else {
                icon.preferredSymbolConfiguration = size
            }
        }
    }

    private func mark(isAnimated: Bool) {
        let active = activeTab
        for (icon, tab) in zip(icons, tabs) {
            let isOn = tab == active
            icon.tintColor = isOn ? look?.plateLabel : look?.secondaryLabel.withAlphaComponent(0.72)
            icon.accessibilityTraits = isOn ? [.button, .selected] : .button
        }
        guard bounds.width > 0, !icons.isEmpty, icons.allSatisfy({ $0.frame.width > 0 }) else { return }
        let move = { self.plate.frame = self.plateFrame }
        if isAnimated, window != nil, !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(
                withDuration: 0.16, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut],
                animations: move
            )
        } else {
            move()
        }
    }

    private var plateFrame: CGRect {
        let active = activeTab
        guard let icon = zip(icons, tabs).first(where: { $0.1 == active })?.0 else { return .zero }
        let diameter = min(max(icon.frame.width - 2, 24), min(bounds.height - 6, 28))
        let width = max(diameter, min(icon.frame.width, 30))
        return CGRect(x: icon.frame.midX - width / 2, y: bounds.midY - diameter / 2, width: width, height: diameter)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let count = max(icons.count, 1)
        let step = bounds.width / CGFloat(count)
        symbolSize = step < 25 ? 12 : 14.5
        for (place, icon) in icons.enumerated() {
            icon.frame = CGRect(x: step * CGFloat(place), y: 0, width: step, height: bounds.height)
        }
        plate.frame = plateFrame
        plate.layer.cornerRadius = min(plate.frame.width, plate.frame.height) / 2
    }

    // The icons are only looked at: the finger is this view's.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        super.hitTest(point, with: event) == nil ? nil : self
    }

    private func place(under touch: UITouch) -> Int {
        YapEmojiCategoryStrip.place(at: touch.location(in: self).x, width: bounds.width, count: icons.count)
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard !tabs.isEmpty else { return false }
        let place = place(under: touch)
        self.place = place
        activate(tabs[place], isScrub: false)
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard !tabs.isEmpty else { return false }
        let place = place(under: touch)
        if place != self.place {
            self.place = place
            activate(tabs[place], isScrub: true)
        }
        return true
    }

    /// A finger that slides along the tabs is no swipe back, nor a pull on what the keyboard is in.
    override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        !isTracking && super.gestureRecognizerShouldBegin(recognizer)
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) { place = nil }
    override func cancelTracking(with event: UIEvent?) { place = nil }
}

// MARK: - What a Long Press Offers

/// Over a held emoji: what it is called, its skin tones, and a pin. The finger that opened it may
/// slide to one of them and let go, or lift and tap.
@MainActor
final class YapEmojiPopoverView: UIView {
    enum Target: Equatable {
        case tone(YapEmojiSkinTone)
        case pin
    }

    let emoji: YapEmoji
    var onChoose: ((Target) -> Void)?

    private let look: YapEmojiPickerLook
    private let name = UILabel()
    private let row = UIView()
    private let toneDivider = UIView()
    private var tones: [(tone: YapEmojiSkinTone, button: UIButton)] = []
    private var pin: UIButton?
    private let current: YapEmojiSkinTone
    /// The one the finger is on.
    private(set) var target: Target?

    private static let padding: CGFloat = 5
    private static let headHeight: CGFloat = 30
    private static let toneSide: CGFloat = 42

    /// - Parameter isPinned: `nil` where nothing can be pinned.
    init(_ emoji: YapEmoji, tone: YapEmojiSkinTone, isPinned: Bool?, look: YapEmojiPickerLook) {
        self.emoji = emoji
        self.look = look
        current = tone
        super.init(frame: .zero)
        backgroundColor = look.panel
        layer.cornerRadius = 13
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        layer.borderColor = look.secondaryLabel.withAlphaComponent(0.25).cgColor
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.28
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: 3)
        accessibilityIdentifier = "yap_keyboard_emoji_popover"

        name.text = emoji.title
        name.font = .systemFont(ofSize: 13, weight: .semibold)
        name.textColor = look.label
        name.adjustsFontSizeToFitWidth = true
        name.minimumScaleFactor = 0.75
        name.accessibilityIdentifier = "yap_keyboard_emoji_name"
        addSubview(name)

        if emoji.supportsSkinTones {
            row.accessibilityIdentifier = "yap_keyboard_skin_tones"
            addSubview(row)
            toneDivider.backgroundColor = look.secondaryLabel.withAlphaComponent(0.24)
            toneDivider.isUserInteractionEnabled = false
            row.addSubview(toneDivider)
            for tone in YapEmojiSkinTone.allCases {
                let button = makeButton(.tone(tone))
                button.setTitle(emoji.applying(tone), for: .normal)
                button.titleLabel?.font = .systemFont(ofSize: 28)
                button.accessibilityLabel = "\(emoji.name), \(tone.title)"
                if tone == current { button.accessibilityTraits.insert(.selected) }
                row.addSubview(button)
                tones.append((tone, button))
            }
        }
        if let isPinned {
            let button = makeButton(.pin)
            button.accessibilityIdentifier = "yap_keyboard_emoji_pin"
            button.titleLabel?.font = .systemFont(ofSize: 13, weight: .medium)
            button.setTitleColor(look.accent, for: .normal)
            button.tintColor = look.accent
            addSubview(button)
            pin = button
            showPin(isPinned)
        }
        mark()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func makeButton(_ target: Target) -> UIButton {
        let button = UIButton(type: .custom)
        button.layer.cornerRadius = 9
        button.layer.cornerCurve = .continuous
        button.addAction(UIAction { [weak self] _ in self?.onChoose?(target) }, for: .touchUpInside)
        return button
    }

    /// What the button says it does.
    func showPin(_ isPinned: Bool) {
        let symbol = UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        pin?.setTitle(isPinned ? " Unpin" : " Pin", for: .normal)
        pin?.setImage(UIImage(systemName: isPinned ? "pin.slash.fill" : "pin.fill", withConfiguration: symbol), for: .normal)
        pin?.accessibilityLabel = isPinned ? "Unpin" : "Pin"
    }

    var wantedSize: CGSize {
        let names = ceil(name.sizeThatFits(CGSize(width: 1_000, height: Self.headHeight)).width)
        let head = names + 12 + (pin == nil ? 8 : 80)
        let row = tones.isEmpty ? 0 : Self.toneSide * CGFloat(tones.count)
        return CGSize(
            width: min(max(head, row), 300) + 2 * Self.padding,
            height: Self.headHeight + (tones.isEmpty ? 0 : Self.toneSide) + 2 * Self.padding
        )
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: layer.cornerRadius).cgPath
        let inside = bounds.insetBy(dx: Self.padding, dy: Self.padding), pinWidth: CGFloat = pin == nil ? 0 : 76
        let head = min(Self.headHeight, inside.height)
        name.frame = CGRect(x: inside.minX + 8, y: inside.minY, width: max(inside.width - pinWidth - 12, 0), height: head)
        pin?.frame = CGRect(x: inside.maxX - pinWidth, y: inside.minY + 1, width: pinWidth, height: head - 2)
        row.frame = CGRect(x: inside.minX, y: inside.minY + head, width: inside.width, height: max(inside.height - head, 0))
        let step = row.bounds.width / CGFloat(max(tones.count, 1))
        for (place, tone) in tones.enumerated() {
            tone.button.frame = CGRect(x: step * CGFloat(place), y: 0, width: step, height: row.bounds.height)
        }
        if tones.count > 1 {
            toneDivider.isHidden = false
            toneDivider.frame = CGRect(x: step.rounded() - 0.5, y: 8, width: 1, height: max(row.bounds.height - 16, 0))
        } else {
            toneDivider.isHidden = true
        }
    }

    private func mark() {
        for (tone, button) in tones {
            let isUnder = target == .tone(tone)
            button.backgroundColor = isUnder ? look.accent.withAlphaComponent(0.35)
                : tone == current && target == nil ? look.plate : nil
        }
        pin?.backgroundColor = target == .pin ? look.accent.withAlphaComponent(0.25) : nil
    }

    /// The finger that opened it moved to a point of this view. Whether it is on another one now.
    func move(to point: CGPoint) -> Bool {
        var now: Target?
        // A finger is not exact: a little beside it still counts.
        if bounds.insetBy(dx: -10, dy: -14).contains(point) {
            if !tones.isEmpty, point.y >= row.frame.minY {
                let place = YapEmojiCategoryStrip.place(at: point.x - row.frame.minX, width: row.frame.width, count: tones.count)
                now = .tone(tones[place].tone)
            } else if let pin, point.x >= pin.frame.minX - 6 {
                now = .pin
            }
        }
        guard now != target else { return false }
        target = now
        mark()
        return now != nil
    }
}

/// Hears of every finger that lands, and takes none of them.
private final class YapTouchDownRecognizer: UIGestureRecognizer {
    var onTouch: ((UITouch) -> Void)?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        touches.first.map { onTouch?($0) }
        state = .failed
    }
}

// MARK: - The Drawer

@MainActor
final class YapEmojiPickerView: UIView {
    /// Everything the drawer shows, as the model has it.
    struct Content {
        var shelf: YapEmojiShelf
        /// Recent stickers displayed at the leading edge of `RECENT` (always ignored under Privacy Lock).
        var recentStickers: [YapCustomSticker] = []
        var tones: YapEmojiSkinTones
        var pinned: Set<String>
        var canPin: Bool
        var isPrivacyLocked: Bool
        var category: YapEmojiCategory
        /// Another one than the last time: the grid goes to `category`.
        var jump: Int
        /// The user asked for it, and may see it move.
        var isJumpAnimated: Bool
        var isCompact: Bool
        /// Whether the leading Stickers tab is shown in the bottom category strip (always false under Privacy Lock).
        var showsStickersTab: Bool = false
        /// Whether the inline Stickers tab is currently active (hides the emoji grid while keeping the category bar).
        var isStickersSelected: Bool = false
        /// Over the letters the tabs are at the bottom, with a key this wide on either side of them.
        /// `nil`: they are over the grid, from one end to the other.
        var barEnds: CGFloat?
        var look: YapEmojiPickerLook
    }

    enum Feel {
        /// An emoji was typed.
        case key
        case tap
        /// The finger passed over another one.
        case tick
        case hold
        case pin(Bool)
    }

    /// An emoji to type, and the tone where one was picked for it.
    var onPick: ((YapEmoji, YapEmojiSkinTone?) -> Void)?
    /// A recent sticker tapped inside the `RECENT` section.
    var onPickSticker: ((YapCustomSticker) -> Void)?
    /// Returns a cached thumbnail immediately or triggers async decoding on demand.
    var loadStickerThumbnail: ((YapCustomSticker, @escaping @MainActor (UIImage?) -> Void) -> UIImage?)?
    /// The grid is at another section.
    var onCategory: ((YapEmojiCategory) -> Void)?
    /// The user tapped the inline Stickers tab on the category strip.
    var onStickers: (() -> Void)?
    /// Whether it could be done.
    var onPin: ((YapEmoji, Bool) -> Bool)?
    var onFeel: ((Feel) -> Void)?

    let bar = YapEmojiCategoryBar()
    let grid = YapEmojiGrid()
    private(set) var popover: YapEmojiPopoverView?
    private weak var heldCell: YapEmojiCell?
    private var content: Content?
    private let hold = UILongPressGestureRecognizer()
    private var holdBegan = CGPoint.zero
    private var hasSlid = false
    /// The finger that is down put away what a long press offered, and does nothing else.
    private(set) var isTouchSpent = false

    /// How high the tabs are over the letters, and the keys beside them.
    static func barHeight(isCompact: Bool) -> CGFloat { isCompact ? 32 : 36 }
    /// How long an emoji is held for what it offers.
    static let holdDelay: TimeInterval = 0.32
    /// A finger that moved no further than this has not gone anywhere.
    private static let slack: CGFloat = 12

    init() {
        super.init(frame: .zero)
        clipsToBounds = true
        for view in [grid, bar] { addSubview(view) }
        bar.onTap = { [weak self] in self?.go(to: $0, isAnimated: true, feel: .tap) }
        bar.onScrub = { [weak self] in self?.go(to: $0, isAnimated: false, feel: .tick) }
        bar.onStickers = { [weak self] in
            guard let self else { return }
            self.dismiss(isAnimated: false)
            self.onFeel?(.tap)
            self.bar.isStickersSelected = true
            self.onStickers?()
        }
        grid.onPick = { [weak self] emoji in
            self?.onFeel?(.key)
            self?.onPick?(emoji, nil)
        }
        grid.onPickSticker = { [weak self] sticker in
            self?.onFeel?(.key)
            self?.onPickSticker?(sticker)
        }
        grid.loadStickerThumbnail = { [weak self] sticker, completion in
            self?.loadStickerThumbnail?(sticker, completion)
        }
        grid.mayPick = { [weak self] in self?.isTouchSpent != true }
        grid.onSection = { [weak self] category in
            guard let self, self.bar.category != category else { return }
            self.bar.category = category
            self.onCategory?(category)
        }
        grid.onDrag = { [weak self] in self?.dismiss() }
        grid.onHold = { [weak self] path in self?.offer(at: path) ?? false }
        hold.addTarget(self, action: #selector(held))
        hold.minimumPressDuration = Self.holdDelay
        grid.addGestureRecognizer(hold)
        let touch = YapTouchDownRecognizer()
        touch.cancelsTouchesInView = false
        touch.onTouch = { [weak self] touch in
            guard let self else { return }
            self.landed(at: touch.location(in: self))
        }
        addGestureRecognizer(touch)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ content: Content) {
        let old = self.content
        self.content = content
        // Before anything else: what it offers may be the user's own.
        if content.isPrivacyLocked, old?.isPrivacyLocked != true { dismiss(isAnimated: false) }
        if old?.look != content.look { bar.show(content.look) }
        bar.showsStickersTab = content.showsStickersTab && !content.isPrivacyLocked
        bar.isStickersSelected = content.isStickersSelected && !content.isPrivacyLocked
        grid.isHidden = bar.isStickersSelected
        grid.show(tones: content.tones, pinned: content.pinned, look: content.look, isCompact: content.isCompact)
        // One order of the user's own after another can wait until the old one is out of sight.
        // What is not theirs, or not any more, cannot.
        let visibleStickers = content.isPrivacyLocked ? [] : content.recentStickers
        grid.show(
            content.shelf,
            recentStickers: visibleStickers,
            isLater: grid.isLeavingRecents && content.shelf.isOwn && grid.shelf.isOwn && !content.isPrivacyLocked
        )
        if old == nil || old?.barEnds != content.barEnds || old?.isCompact != content.isCompact { setNeedsLayout() }
        if old == nil || old?.jump != content.jump {
            // Where it goes depends on the size it has.
            layoutIfNeeded()
            bar.category = content.category
            grid.jump(to: content.category, isAnimated: content.isJumpAnimated && old != nil)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let content else { return }
        let height = min(content.barEnds == nil ? 30 : Self.barHeight(isCompact: content.isCompact), bounds.height)
        var rest = bounds
        rest.size.height -= height
        if let ends = content.barEnds {
            bar.frame = CGRect(x: ends, y: rest.maxY, width: max(bounds.width - 2 * ends, 0), height: height)
        } else {
            bar.frame = CGRect(x: 4, y: 0, width: max(bounds.width - 8, 0), height: height)
            rest.origin.y = height
        }
        if grid.frame != rest {
            dismiss(isAnimated: false)
            grid.place(at: rest)
        }
    }

    override func willMove(toWindow window: UIWindow?) {
        super.willMove(toWindow: window)
        if window == nil { dismiss(isAnimated: false) }
    }

    private func go(to category: YapEmojiCategory, isAnimated: Bool, feel: Feel) {
        dismiss(isAnimated: false)
        onFeel?(feel)
        bar.isStickersSelected = false
        bar.category = category
        grid.isHidden = false
        grid.jump(to: category, isAnimated: isAnimated)
        onCategory?(category)
    }

    // MARK: What a Long Press Offers

    /// A finger landed. Beside what is offered it puts that away, and types nothing.
    func landed(at point: CGPoint) {
        isTouchSpent = false
        guard let popover, !popover.frame.contains(point) else { return }
        isTouchSpent = grid.frame.contains(point)
        dismiss()
    }

    @objc private func held(_ press: UILongPressGestureRecognizer) {
        let point = press.location(in: self)
        switch press.state {
        case .began: holdBegan(at: point)
        case .changed: holdMoved(to: point)
        case .ended: holdEnded(at: point)
        default: dismiss()
        }
    }

    func holdBegan(at point: CGPoint) {
        guard !isTouchSpent, let path = grid.indexPathForItem(at: convert(point, to: grid)) else { return }
        holdBegan = point
        hasSlid = false
        if offer(at: path) { onFeel?(.hold) }
    }

    func holdMoved(to point: CGPoint) {
        guard let popover else { return }
        if !hasSlid { hasSlid = hypot(point.x - holdBegan.x, point.y - holdBegan.y) > Self.slack }
        guard hasSlid else { return }
        if popover.move(to: convert(point, to: popover)) { onFeel?(.tick) }
    }

    func holdEnded(at point: CGPoint) {
        guard let popover else { return }
        // It lifted where it was: what is offered stays, to be tapped.
        guard hasSlid else { return }
        if let target = popover.target { choose(target) } else { dismiss() }
    }

    /// Where what a held emoji offers goes. It may be over the tabs, but not over the keys beside
    /// them: those are not this view's, and would be in front of it.
    private func place(for size: CGSize, over cell: CGRect) -> CGRect {
        let frame = YapEmojiPopoverLayout.frame(size: size, over: cell, in: bounds)
        guard content?.barEnds != nil, frame.maxY > bar.frame.minY else { return frame }
        let between = CGRect(x: bar.frame.minX, y: 0, width: bar.frame.width, height: bounds.height)
        return YapEmojiPopoverLayout.frame(size: size, over: cell, in: between)
    }

    @discardableResult
    private func offer(at path: IndexPath) -> Bool {
        guard let content, let emoji = grid.emoji(at: path), let cell = grid.cellForItem(at: path) as? YapEmojiCell else {
            return false
        }
        dismiss(isAnimated: false)
        let made = YapEmojiPopoverView(
            emoji, tone: content.tones.tone(for: emoji),
            isPinned: content.canPin ? content.pinned.contains(emoji.character) : nil, look: content.look
        )
        made.onChoose = { [weak self] in self?.choose($0) }
        made.frame = place(for: made.wantedSize, over: grid.convert(cell.frame, to: self))
        addSubview(made)
        made.layoutIfNeeded()
        popover = made
        cell.isHeld = true
        heldCell = cell
        if !UIAccessibility.isReduceMotionEnabled {
            made.alpha = 0
            made.transform = CGAffineTransform(scaleX: 0.92, y: 0.92)
            UIView.animate(withDuration: 0.14, delay: 0, options: [.allowUserInteraction, .curveEaseOut]) {
                made.alpha = 1
                made.transform = .identity
            }
        }
        if UIAccessibility.isVoiceOverRunning { UIAccessibility.post(notification: .layoutChanged, argument: made) }
        return true
    }

    private func choose(_ target: YapEmojiPopoverView.Target) {
        guard let popover, let content else { return }
        let emoji = popover.emoji
        switch target {
        case .tone(let tone):
            onFeel?(.key)
            dismiss()
            onPick?(emoji, tone)
        case .pin:
            let isPinned = !content.pinned.contains(emoji.character)
            guard onPin?(emoji, isPinned) == true else { return dismiss() }
            onFeel?(.pin(isPinned))
            // It says so for a moment before it goes.
            popover.showPin(isPinned)
            popover.isUserInteractionEnabled = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self, weak popover] in
                if let self, let popover, self.popover === popover { self.dismiss() }
            }
        }
    }

    func dismiss(isAnimated: Bool = true) {
        heldCell?.isHeld = false
        heldCell = nil
        guard let popover else { return }
        self.popover = nil
        popover.isUserInteractionEnabled = false
        guard isAnimated, window != nil, !UIAccessibility.isReduceMotionEnabled else { return popover.removeFromSuperview() }
        UIView.animate(withDuration: 0.12, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            popover.alpha = 0
        } completion: { _ in popover.removeFromSuperview() }
    }

    override func accessibilityPerformEscape() -> Bool {
        guard popover != nil else { return false }
        dismiss(isAnimated: false)
        return true
    }
}
