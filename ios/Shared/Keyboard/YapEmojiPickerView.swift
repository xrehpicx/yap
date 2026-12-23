import UIKit
import YapCore

// The emoji drawer: a way to look for one, a tab for each category, and under them every emoji
// there is on one long page. `YapKeyboardDrawerModel` knows what the user's own are and what
// Privacy Lock takes away; `YapEmojiGridMetrics` knows where everything is.
//
// It is all UIKit. The cells are used again as the page scrolls, and nothing is held for an emoji
// that is not on screen.

struct YapEmojiPickerLook: Equatable {
    var label: UIColor
    var secondaryLabel: UIColor
    var pill: UIColor
    var pillLabel: UIColor
    /// Behind the tab that is on, and under a touched emoji.
    var plate: UIColor
    var plateLabel: UIColor
    /// Behind what a long press offers. Solid: the emoji under it must not show through.
    var panel: UIColor
    var accent: UIColor
}

// MARK: - The Grid

/// Puts everything where the grid's metrics say. It keeps no attributes: those of what is on
/// screen are made when they are asked for.
final class YapEmojiGridLayout: UICollectionViewLayout {
    private var metrics: YapEmojiGridMetrics? { (collectionView as? YapEmojiGrid)?.metrics }

    override var collectionViewContentSize: CGSize {
        metrics.map { CGSize(width: $0.width, height: $0.contentHeight) } ?? .zero
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard let metrics else { return [] }
        return metrics.sections(from: rect.minY, to: rect.maxY).flatMap { section -> [UICollectionViewLayoutAttributes] in
            var found = metrics.items(in: section, from: rect.minY, to: rect.maxY).compactMap {
                layoutAttributesForItem(at: IndexPath(item: $0, section: section))
            }
            if metrics.header(of: section).intersects(rect), let header = layoutAttributesForSupplementaryView(
                ofKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: section)
            ) { found.append(header) }
            return found
        }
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
        guard let metrics else { return nil }
        let attributes = UICollectionViewLayoutAttributes(forSupplementaryViewOfKind: kind, with: path)
        attributes.frame = metrics.header(of: path.section)
        return attributes
    }

    override func shouldInvalidateLayout(forBoundsChange bounds: CGRect) -> Bool { bounds.width != metrics?.width }
}

/// The name of a section, over it.
final class YapEmojiHeaderView: UICollectionReusableView {
    static let reuseID = "header"
    let label = UILabel()
    var inset: CGFloat = 0 { didSet { if inset != oldValue { setNeedsLayout() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        addSubview(label)
        isAccessibilityElement = true
        accessibilityTraits = .header
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.inset(by: UIEdgeInsets(top: 2, left: inset, bottom: 0, right: inset))
    }

    func show(_ title: String, color: UIColor) {
        label.text = title.uppercased()
        label.textColor = color
        accessibilityLabel = title
    }
}

/// Every emoji, in ten sections.
@MainActor
final class YapEmojiGrid: UICollectionView, UICollectionViewDataSource, UICollectionViewDelegate {
    static let categories = YapEmojiCategory.allCases

    var onPick: ((YapEmoji) -> Void)?
    /// Whether the finger that is down is there to pick one.
    var mayPick: (() -> Bool)?
    /// The user scrolled to another section.
    var onSection: ((YapEmojiCategory) -> Void)?
    var onDrag: (() -> Void)?
    /// VoiceOver asked for what a long press offers.
    var onHold: ((IndexPath) -> Bool)?

    private(set) var metrics = YapEmojiGridMetrics(counts: [], width: 0, side: 44, headerHeight: 0)
    private(set) var shelf = YapEmojiShelf()
    private var tones = YapEmojiSkinTones()
    private var pinned: Set<String> = []
    private var look: YapEmojiPickerLook?
    private var side: CGFloat = 44
    private var headerHeight: CGFloat = 22
    /// A section to go to once there is a page to go there on.
    private var awaited: YapEmojiCategory?
    /// The page moves because it was told to, and says nothing of the sections it passes.
    private var isJumping = false
    /// A new order for the Recent section, which is still seen on its way out.
    private var nextShelf: YapEmojiShelf?

    init() {
        super.init(frame: .zero, collectionViewLayout: YapEmojiGridLayout())
        backgroundColor = .clear
        showsVerticalScrollIndicator = false
        isPrefetchingEnabled = false
        scrollsToTop = false
        // An emoji shows that it is touched the moment it is, and not once this is no scroll.
        delaysContentTouches = false
        contentInsetAdjustmentBehavior = .never
        register(YapEmojiCell.self, forCellWithReuseIdentifier: YapEmojiCell.reuseID)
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

    private var pointSize: CGFloat { side * 0.68 }

    func emoji(at path: IndexPath) -> YapEmoji? {
        guard Self.categories.indices.contains(path.section) else { return nil }
        if path.section == 0 { return shelf.emoji.indices.contains(path.item) ? shelf.emoji[path.item] : nil }
        return YapEmojiCatalog.shared.emoji(at: path.item, in: Self.categories[path.section])
    }

    private func count(in section: Int) -> Int {
        section == 0 ? shelf.emoji.count : YapEmojiCatalog.shared.count(in: Self.categories[section])
    }

    private func measured() -> YapEmojiGridMetrics {
        YapEmojiGridMetrics(
            counts: Self.categories.indices.map(count), width: bounds.width, side: side, headerHeight: headerHeight
        )
    }

    // MARK: What it is told

    func show(tones: YapEmojiSkinTones, pinned: Set<String>, look: YapEmojiPickerLook, isCompact: Bool) {
        let isAnother = tones != self.tones || pinned != self.pinned || look != self.look
        (self.tones, self.pinned, self.look) = (tones, pinned, look)
        let side: CGFloat = isCompact ? 38 : 44
        if side != self.side {
            self.side = side
            headerHeight = isCompact ? 18 : 22
            measureAgain()
            setNeedsLayout()
        }
        if isAnother { drawAgain() }
    }

    /// The Recent section has something else in it. Whatever is on screen of the others stays where
    /// it is.
    ///
    /// - Parameter isLater: once the page has arrived where it is on its way to.
    func show(_ shelf: YapEmojiShelf, isLater: Bool = false) {
        if isLater {
            nextShelf = shelf
            return
        }
        nextShelf = nil
        guard shelf != self.shelf else { return }
        let old = metrics, offset = contentOffset.y
        let isSameSize = shelf.emoji.count == self.shelf.emoji.count
        self.shelf = shelf
        guard bounds.width > 0, old.width > 0, window != nil else {
            metrics = measured()
            return reloadData()
        }
        if isSameSize { return drawAgain() }
        metrics = measured()
        silently {
            UIView.performWithoutAnimation {
                collectionViewLayout.invalidateLayout()
                reloadSections([0])
                layoutIfNeeded()
                let kept = metrics.offset(keeping: offset, from: old, viewport: bounds.height)
                if contentOffset.y != kept { contentOffset.y = kept }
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
        let target = metrics.offset(of: section, viewport: bounds.height)
        let isAnimated = isAnimated && window != nil && !UIAccessibility.isReduceMotionEnabled
        isJumping = true
        let start = isAnimated ? metrics.approach(to: target, from: contentOffset.y, viewport: bounds.height) : target
        // Also where it is there already: a page that still runs on stops.
        setContentOffset(CGPoint(x: 0, y: start), animated: false)
        if abs(target - start) > 0.5 {
            setContentOffset(CGPoint(x: 0, y: target), animated: true)
        } else {
            arrived()
        }
    }

    /// On its way from the Recent section to another, with some of it still on screen.
    var isLeavingRecents: Bool { isJumping && contentOffset.y < metrics.header(of: 1).minY }

    private func arrived() {
        isJumping = false
        if let nextShelf { show(nextShelf) }
    }

    private func silently(_ work: () -> Void) {
        let was = isJumping
        isJumping = true
        work()
        isJumping = was
    }

    // MARK: Layout

    /// Takes another place in the drawer. UIKit would keep the middle of the page in the middle, and
    /// what is at the top would be another section: that stays at the top here.
    func place(at frame: CGRect) {
        let offset = contentOffset.y
        silently {
            self.frame = frame
            if contentOffset.y != offset { contentOffset.y = offset }
            layoutIfNeeded()
        }
    }

    override func layoutSubviews() {
        if bounds.width != metrics.width { measureAgain() }
        super.layoutSubviews()
        if let awaited, bounds.width > 0, bounds.height > 0 { jump(to: awaited, isAnimated: false) }
    }

    /// Another width or other sizes: what was at the top stays there.
    private func measureAgain() {
        let old = metrics
        metrics = measured()
        collectionViewLayout.invalidateLayout()
        guard old.width > 0, bounds.width > 0 else { return }
        silently { contentOffset.y = metrics.offset(showingTopOf: contentOffset.y, in: old, viewport: bounds.height) }
        for case let path in indexPathsForVisibleItems { (cellForItem(at: path) as? YapEmojiCell).map { fill($0, path) } }
    }

    private func drawAgain() {
        for path in indexPathsForVisibleItems { (cellForItem(at: path) as? YapEmojiCell).map { fill($0, path) } }
        for path in indexPathsForVisibleSupplementaryElements(ofKind: Self.elementKindSectionHeader) {
            (supplementaryView(forElementKind: Self.elementKindSectionHeader, at: path) as? YapEmojiHeaderView)
                .map { fill($0, path) }
        }
    }

    // MARK: Cells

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
        // In line with the emoji under it, which stand in the middle of their columns.
        header.inset = max((metrics.frame(of: 0, in: path.section).width - side * 0.8) / 2, 0) + YapEmojiGridMetrics.margin
        header.show(category == .recents ? shelf.title : category.title, color: look?.secondaryLabel ?? .secondaryLabel)
    }

    func numberOfSections(in view: UICollectionView) -> Int { Self.categories.count }

    func collectionView(_ view: UICollectionView, numberOfItemsInSection section: Int) -> Int { count(in: section) }

    func collectionView(_ view: UICollectionView, cellForItemAt path: IndexPath) -> UICollectionViewCell {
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
        if let emoji = emoji(at: path) { onPick?(emoji) }
    }

    // MARK: Scrolling

    func scrollViewWillBeginDragging(_ scroll: UIScrollView) {
        arrived()
        onDrag?()
    }

    func scrollViewDidScroll(_ scroll: UIScrollView) {
        guard !isJumping, !metrics.counts.isEmpty, bounds.height > 0 else { return }
        onSection?(Self.categories[metrics.section(scrolledTo: contentOffset.y, viewport: bounds.height)])
    }

    func scrollViewDidEndScrollingAnimation(_ scroll: UIScrollView) { arrived() }
}

// MARK: - The Category Bar

/// A tab for each section. A tap goes there, and a finger that slides along goes through all of
/// them.
@MainActor
final class YapEmojiCategoryBar: UIControl {
    var onTap: ((YapEmojiCategory) -> Void)?
    var onScrub: ((YapEmojiCategory) -> Void)?

    private final class Icon: UIImageView {
        var onActivate: (() -> Void)?
        override func accessibilityActivate() -> Bool {
            onActivate?()
            return onActivate != nil
        }
    }

    private let plate = UIView()
    private let icons: [Icon]
    private var look: YapEmojiPickerLook?
    /// The one the finger is on.
    private var place: Int?

    /// The section that is looked at.
    var category = YapEmojiCategory.smileys {
        didSet { if category != oldValue { mark(isAnimated: true) } }
    }

    init() {
        icons = YapEmojiGrid.categories.map { category in
            let icon = Icon(image: UIImage(systemName: category.symbolName))
            icon.contentMode = .center
            icon.isAccessibilityElement = true
            icon.accessibilityLabel = category.title
            icon.accessibilityIdentifier = "yap_keyboard_emoji_category_\(category.rawValue)"
            return icon
        }
        super.init(frame: .zero)
        plate.isUserInteractionEnabled = false
        plate.layer.cornerCurve = .continuous
        addSubview(plate)
        for (icon, category) in zip(icons, YapEmojiGrid.categories) {
            icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            icon.onActivate = { [weak self] in self?.onTap?(category) }
            addSubview(icon)
        }
        accessibilityIdentifier = "yap_keyboard_emoji_categories"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ look: YapEmojiPickerLook) {
        guard look != self.look else { return }
        self.look = look
        plate.backgroundColor = look.plate
        mark(isAnimated: false)
    }

    private func mark(isAnimated: Bool) {
        for (icon, category) in zip(icons, YapEmojiGrid.categories) {
            let isOn = category == self.category
            icon.tintColor = isOn ? look?.plateLabel : look?.secondaryLabel
            icon.accessibilityTraits = isOn ? [.button, .selected] : .button
        }
        guard bounds.width > 0 else { return }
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
        guard let icon = zip(icons, YapEmojiGrid.categories).first(where: { $0.1 == category })?.0 else { return .zero }
        let size = CGSize(width: min(icon.frame.width, 40), height: min(bounds.height, 26))
        return CGRect(x: icon.frame.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let step = bounds.width / CGFloat(icons.count)
        for (place, icon) in icons.enumerated() {
            icon.frame = CGRect(x: step * CGFloat(place), y: 0, width: step, height: bounds.height)
        }
        plate.frame = plateFrame
        plate.layer.cornerRadius = plate.frame.height / 2
    }

    // The icons are only looked at: the finger is this view's.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        super.hitTest(point, with: event) == nil ? nil : self
    }

    private func place(under touch: UITouch) -> Int {
        YapEmojiCategoryStrip.place(at: touch.location(in: self).x, width: bounds.width, count: icons.count)
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let place = place(under: touch)
        self.place = place
        onTap?(YapEmojiGrid.categories[place])
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let place = place(under: touch)
        if place != self.place {
            self.place = place
            onScrub?(YapEmojiGrid.categories[place])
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

// MARK: - The Search Pill

/// The way to the letters, which look for an emoji.
final class YapEmojiSearchPill: UIControl {
    private let icon = UIImageView(image: UIImage(systemName: "magnifyingglass"))
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        icon.contentMode = .center
        label.text = "Search Emoji"
        label.font = .systemFont(ofSize: 14)
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.8
        layer.cornerCurve = .continuous
        addSubview(icon)
        addSubview(label)
        isAccessibilityElement = true
        accessibilityLabel = "Search Emoji"
        accessibilityTraits = .button
        accessibilityIdentifier = "yap_keyboard_emoji_search_begin"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ look: YapEmojiPickerLook) {
        backgroundColor = look.pill
        icon.tintColor = look.pillLabel.withAlphaComponent(0.6)
        label.textColor = look.pillLabel.withAlphaComponent(0.6)
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.55 : 1 }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
        icon.frame = CGRect(x: 8, y: 0, width: 20, height: bounds.height)
        label.frame = CGRect(x: 32, y: 0, width: max(bounds.width - 42, 0), height: bounds.height)
    }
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
        var tones: YapEmojiSkinTones
        var pinned: Set<String>
        var canPin: Bool
        var isPrivacyLocked: Bool
        var category: YapEmojiCategory
        /// Another one than the last time: the grid goes to `category`.
        var jump: Int
        /// The user asked for it, and may see it move.
        var isJumpAnimated: Bool
        var canSearch: Bool
        var isCompact: Bool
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

    var onSearch: (() -> Void)?
    /// An emoji to type, and the tone where one was picked for it.
    var onPick: ((YapEmoji, YapEmojiSkinTone?) -> Void)?
    /// The grid is at another section.
    var onCategory: ((YapEmojiCategory) -> Void)?
    /// Whether it could be done.
    var onPin: ((YapEmoji, Bool) -> Bool)?
    var onFeel: ((Feel) -> Void)?

    let pill = YapEmojiSearchPill()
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

    /// How long an emoji is held for what it offers.
    static let holdDelay: TimeInterval = 0.32
    /// A finger that moved no further than this has not gone anywhere.
    private static let slack: CGFloat = 12

    init() {
        super.init(frame: .zero)
        clipsToBounds = true
        for view in [grid, bar, pill] { addSubview(view) }
        pill.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.dismiss(isAnimated: false)
            self.onFeel?(.tap)
            self.onSearch?()
        }, for: .touchUpInside)
        bar.onTap = { [weak self] in self?.go(to: $0, isAnimated: true, feel: .tap) }
        bar.onScrub = { [weak self] in self?.go(to: $0, isAnimated: false, feel: .tick) }
        grid.onPick = { [weak self] emoji in
            self?.onFeel?(.key)
            self?.onPick?(emoji, nil)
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
        if old?.look != content.look {
            pill.show(content.look)
            bar.show(content.look)
        }
        pill.isHidden = !content.canSearch
        grid.show(tones: content.tones, pinned: content.pinned, look: content.look, isCompact: content.isCompact)
        // One order of the user's own after another can wait until the old one is out of sight.
        // What is not theirs, or not any more, cannot.
        grid.show(content.shelf, isLater: grid.isLeavingRecents && content.shelf.isOwn && grid.shelf.isOwn)
        if old == nil || old?.canSearch != content.canSearch || old?.isCompact != content.isCompact { setNeedsLayout() }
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
        var top: CGFloat = 0
        let side: CGFloat = 8
        if content.isCompact {
            // Side by side: there is more width than height.
            let width = content.canSearch ? min(max(bounds.width * 0.24, 110), 190) : 0
            pill.frame = CGRect(x: side, y: 2, width: width, height: 28)
            let left = content.canSearch ? pill.frame.maxX + 6 : 4
            bar.frame = CGRect(x: left, y: 0, width: max(bounds.width - left - 4, 0), height: 32)
            top = 32
        } else {
            if content.canSearch {
                pill.frame = CGRect(x: side, y: 2, width: max(bounds.width - 2 * side, 0), height: 30)
                top = 34
            }
            bar.frame = CGRect(x: 4, y: top, width: max(bounds.width - 8, 0), height: 30)
            top += 30
        }
        let rest = CGRect(x: 0, y: top, width: bounds.width, height: max(bounds.height - top, 0))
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
        bar.category = category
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
        made.frame = YapEmojiPopoverLayout.frame(size: made.wantedSize, over: grid.convert(cell.frame, to: self), in: bounds)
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
