import UIKit
import YapCore

// Looking for an emoji by name. The letter keys come back and type into the search, not into the
// field, and what they find is on the bar over them.

// MARK: - The Bridge

/// Between the typing engine and the text field. While an emoji is looked for the keys type into
/// `query` here, and the app in front hears nothing of it. Otherwise everything goes on to the
/// field as it is.
///
/// To the typing engine the search is a document of its own whose `traits` have it learn, predict,
/// correct and remember nothing. What is typed is in memory only, and is gone when the search is.
final class YapEmojiSearchBridge: YapTextInputBridge {
    static let longestQuery = 40
    static let traits = YapTextFieldTraits(
        autocapitalizationKind: YapAutocapitalizationKind.none, autocorrectionEnabled: false, spellCheckingEnabled: false,
        smartQuotesEnabled: false, smartDashesEnabled: false, smartInsertDeleteEnabled: false,
        isCodeOrIdentifierField: true
    )

    private let field: any YapTextInputBridge
    /// `nil` when nothing is looked for.
    private var query: String?
    /// The keys changed what is looked for.
    var onChange: ((String) -> Void)?

    init(_ field: any YapTextInputBridge) { self.field = field }

    var isSearching: Bool { query != nil }
    /// The field's own, whatever the keys type into.
    var fieldIdentifier: String? { field.documentIdentifier }
    func begin() { query = "" }
    func end() { query = nil }

    var documentContextBeforeInput: String? { query ?? field.documentContextBeforeInput }
    var documentContextAfterInput: String? { isSearching ? "" : field.documentContextAfterInput }
    var selectedText: String? { isSearching ? nil : field.selectedText }
    var hasText: Bool { query.map { !$0.isEmpty } ?? field.hasText }
    var documentIdentifier: String? { isSearching ? "yap.emoji-search" : field.documentIdentifier }

    func insertText(_ text: String) {
        guard let query else { return field.insertText(text) }
        change(to: String((query + text.filter { !$0.isNewline }).prefix(Self.longestQuery)))
    }

    /// With nothing left of the search it is the user's text again. A held Delete does not get
    /// that far: it stops where there is no more text before the cursor.
    func deleteBackward() {
        guard let query, !query.isEmpty else { return field.deleteBackward() }
        change(to: String(query.dropLast()))
    }

    private func change(to text: String) {
        guard text != query else { return }
        query = text
        onChange?(text)
    }

    /// The search has its cursor at the end.
    func adjustTextPosition(byCharacterOffset offset: Int) {
        if !isSearching { field.adjustTextPosition(byCharacterOffset: offset) }
    }

    var supportsMarkedText: Bool { !isSearching && field.supportsMarkedText }
    func setMarkedText(_ markedText: String, selectedRange: NSRange) {
        if !isSearching { field.setMarkedText(markedText, selectedRange: selectedRange) }
    }
    func unmarkText() {
        if !isSearching { field.unmarkText() }
    }
}

// MARK: - The Bar

/// One emoji, in the drawer and among what a search finds.
final class YapEmojiCell: UICollectionViewCell {
    static let reuseID = "emoji"
    let label = UILabel()
    /// Under the emoji while a finger is on it.
    private var plate: UIColor?
    /// On one that is pinned. Few are: made for the first of them.
    private var pin: CALayer?
    /// What it offers is on screen: it looks touched until that has gone.
    var isHeld = false {
        didSet { if isHeld != oldValue { press() } }
    }
    /// What a long press does, for VoiceOver.
    var onHold: (() -> Bool)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.layer.cornerRadius = 9
        contentView.layer.cornerCurve = .continuous
        label.textAlignment = .center
        label.frame = contentView.bounds
        label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(label)
        isAccessibilityElement = true
        accessibilityTraits = .keyboardKey
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { press() } }
    }

    /// Seen the moment the finger lands, and gone a little after it lifted: a quick tap would
    /// show nothing otherwise.
    private func press() {
        if isHighlighted || isHeld {
            contentView.backgroundColor = plate
            if !UIAccessibility.isReduceMotionEnabled { label.transform = CGAffineTransform(scaleX: 1.16, y: 1.16) }
            return
        }
        UIView.animate(withDuration: 0.18, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState, .curveEaseOut]) {
            self.contentView.backgroundColor = nil
            self.label.transform = .identity
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        isHeld = false
        onHold = nil
        contentView.layer.removeAllAnimations()
        label.layer.removeAllAnimations()
        contentView.backgroundColor = nil
        label.transform = .identity
    }

    /// - Parameters:
    ///   - text: the emoji in the tone it is offered in.
    ///   - pinColor: of the dot on one that is pinned. `nil` for all others.
    func show(_ emoji: YapEmoji, text: String, pointSize: CGFloat, plate: UIColor, pinColor: UIColor? = nil) {
        if label.font.pointSize != pointSize { label.font = .systemFont(ofSize: pointSize) }
        if label.text != text { label.text = text }
        self.plate = plate
        accessibilityLabel = pinColor == nil ? emoji.name : "\(emoji.name), pinned"
        guard pinColor != nil || pin != nil else { return }
        let dot = pin ?? CALayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if pin == nil {
            dot.cornerRadius = 2.5
            contentView.layer.addSublayer(dot)
            pin = dot
        }
        dot.isHidden = pinColor == nil
        dot.backgroundColor = pinColor?.cgColor
        dot.frame = CGRect(x: bounds.midX + pointSize * 0.5, y: bounds.midY - pointSize * 0.6, width: 5, height: 5)
        CATransaction.commit()
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get { onHold.map { hold in [UIAccessibilityCustomAction(name: "More") { _ in hold() }] } }
        set { super.accessibilityCustomActions = newValue }
    }
}

/// The way back to the drawer, what is typed so far, and what it finds.
@MainActor
final class YapEmojiSearchBarView: UIView, UICollectionViewDataSource, UICollectionViewDelegate {
    struct Look: Equatable {
        var pill: UIColor
        var label: UIColor
        var secondaryLabel: UIColor
        var caret: UIColor
    }

    var onBack: (() -> Void)?
    var onPick: ((YapEmoji) -> Void)?

    private(set) var results: [YapEmoji] = []
    private var tones = YapEmojiSkinTones()
    private var plate = UIColor.clear
    private var query = ""

    private let back = UIButton(type: .system)
    private let pill = UIView()
    private let text = UILabel()
    private let caret = UIView()
    private let nothing = UILabel()
    private let found: UICollectionView

    private static let cell: CGFloat = 42

    init() {
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.minimumInteritemSpacing = 0
        layout.minimumLineSpacing = 0
        layout.sectionInset = UIEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
        found = UICollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(frame: .zero)

        back.setImage(
            UIImage(systemName: "chevron.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)),
            for: .normal
        )
        back.accessibilityLabel = "Back to All Emoji"
        back.accessibilityIdentifier = "yap_keyboard_emoji_search_back"
        back.addAction(UIAction { [weak self] _ in self?.onBack?() }, for: .touchUpInside)

        text.font = .systemFont(ofSize: 15)
        text.lineBreakMode = .byTruncatingHead
        caret.layer.cornerRadius = 1
        pill.layer.cornerCurve = .continuous
        pill.addSubview(text)
        pill.addSubview(caret)
        pill.isAccessibilityElement = true
        pill.accessibilityLabel = "Search Emoji"
        pill.accessibilityTraits = .staticText
        pill.accessibilityIdentifier = "yap_keyboard_emoji_search"

        nothing.text = "Nothing for that"
        nothing.font = .systemFont(ofSize: 14)
        nothing.isHidden = true

        found.backgroundColor = .clear
        found.yapHideScrollEdgeEffects()
        found.showsHorizontalScrollIndicator = false
        found.isPrefetchingEnabled = false
        found.delaysContentTouches = false
        found.register(YapEmojiCell.self, forCellWithReuseIdentifier: YapEmojiCell.reuseID)
        found.dataSource = self
        found.delegate = self
        found.accessibilityIdentifier = "yap_keyboard_emoji_search_results"
        for view in [back, pill, nothing, found] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(query: String, results: [YapEmoji], tones: YapEmojiSkinTones, look: Look) {
        let changed = results != self.results || tones != self.tones || look.pill != plate
        self.query = query
        self.results = results
        self.tones = tones
        plate = look.pill
        text.text = query.isEmpty ? "Search" : query
        text.textColor = query.isEmpty ? look.secondaryLabel : look.label
        pill.backgroundColor = look.pill
        pill.accessibilityValue = query
        caret.backgroundColor = look.caret
        back.tintColor = look.secondaryLabel
        nothing.textColor = look.secondaryLabel
        nothing.isHidden = !results.isEmpty
        found.isHidden = results.isEmpty
        setNeedsLayout()
        guard changed else { return }
        found.reloadData()
        found.setContentOffset(.zero, animated: false)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = bounds.height
        back.frame = CGRect(x: 0, y: 0, width: 36, height: height)
        let tall = min(34, max(height - 10, 22)), room = CGFloat(12)
        let wanted = ceil(text.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: tall)).width)
        let width = min(max(wanted + 2 * room + 4, 76), 150)
        pill.frame = CGRect(x: back.frame.maxX, y: (height - tall) / 2, width: width, height: tall)
        pill.layer.cornerRadius = tall / 2
        let typed = min(wanted, width - 2 * room - 4)
        // The caret stands before "Search", and after what is typed.
        text.frame = CGRect(x: query.isEmpty ? room + 4 : room, y: 0, width: typed, height: tall)
        caret.frame = CGRect(x: query.isEmpty ? room : room + typed + 2, y: (tall - 17) / 2, width: 2, height: 17)
        let rest = CGRect(x: pill.frame.maxX, y: 0, width: max(bounds.width - pill.frame.maxX, 0), height: height)
        nothing.frame = rest.insetBy(dx: min(12, rest.width / 2), dy: 0)
        if found.frame != rest {
            found.frame = rest
            (found.collectionViewLayout as? UICollectionViewFlowLayout)?.itemSize = CGSize(width: Self.cell, height: max(height, 1))
        }
    }

    func collectionView(_ view: UICollectionView, numberOfItemsInSection section: Int) -> Int { results.count }

    func collectionView(_ view: UICollectionView, cellForItemAt path: IndexPath) -> UICollectionViewCell {
        let cell = view.dequeueReusableCell(withReuseIdentifier: YapEmojiCell.reuseID, for: path)
        if let cell = cell as? YapEmojiCell, results.indices.contains(path.item) {
            let emoji = results[path.item]
            cell.show(emoji, text: tones.text(for: emoji), pointSize: 27, plate: plate)
        }
        return cell
    }

    func collectionView(_ view: UICollectionView, didSelectItemAt path: IndexPath) {
        view.deselectItem(at: path, animated: false)
        if results.indices.contains(path.item) { onPick?(results[path.item]) }
    }
}
