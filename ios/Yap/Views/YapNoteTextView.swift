import SwiftUI
import UIKit
import YapCore

// Where a note is written. The text view does what every text view does: autocorrect, other
// keyboards, dictation, Writing Tools. What it did is then handed to `YapNoteEditing`, which
// answers with the note as it should be, and only what is different is put back.

extension YapNoteColor {
    var uiColor: UIColor { UIColor(red: red, green: green, blue: blue, alpha: 1) }
    var color: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: 1) }
}

struct YapNoteTextView: UIViewRepresentable {
    fileprivate(set) var editing: YapNoteEditing
    let paper: YapNotePaper
    /// Writes in the note, and returns it as it is then. `nil` once it is closed.
    let edit: ((inout YapNoteEditing) -> Void) -> YapNoteEditing?
    var onTick: (_ isDone: Bool) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> YapNoteUITextView {
        let view = YapNoteUITextView()
        view.delegate = context.coordinator
        view.noteUndoManager.owner = context.coordinator
        view.onTick = { [weak coordinator = context.coordinator] place in coordinator?.tick(at: place) }
        view.onToggle = { [weak coordinator = context.coordinator] style in coordinator?.change { $0.toggle(style) } }
        view.onComposed = { [weak coordinator = context.coordinator] in coordinator?.takeSoon() }
        context.coordinator.view = view
        context.coordinator.render(editing, isFirst: true)
        // A clean sheet is there to be written on.
        view.startsWriting = editing.isBlank
        return view
    }

    func updateUIView(_ view: YapNoteUITextView, context: Context) {
        // Asked for so that another size of text is shown at once.
        _ = context.environment.dynamicTypeSize
        context.coordinator.update(self)
    }

    static func dismantleUIView(_ view: YapNoteUITextView, coordinator: Coordinator) {
        // The words an input method was still holding belong in the note.
        coordinator.finishComposing()
        view.delegate = nil
    }

    // MARK: - Between The Two

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        private(set) var parent: YapNoteTextView
        weak var view: YapNoteUITextView?
        /// What the text view shows, which the note in `parent` can be ahead of.
        private var screen: YapNoteOnScreen
        private var isTaking = false
        /// Something was to be shown while an input method was at it.
        private var isLate = false
        /// What the keyboard said it was about to do.
        private var proposed: YapNoteEdit?
        private var isRendering = false
        private var sweepCount = 0

        init(_ parent: YapNoteTextView) {
            self.parent = parent
            screen = YapNoteOnScreen(parent.editing)
            sweepCount = parent.editing.sweepCount
        }

        // MARK: From the keyboard

        func textView(
            _ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String
        ) -> Bool {
            proposed = YapNoteEdit(range.location, range.location + range.length, text)
            return true
        }

        func textViewDidChange(_ textView: UITextView) {
            // An input method is still at it. It is taken in once it is done.
            guard textView.markedTextRange == nil else { return }
            takeWhatWasTyped()
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            finishComposing()
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isRendering, textView.markedTextRange == nil else { return }
            // The words first: `textViewDidChange` is on its way with them.
            guard !screen.isBehind, isAsShown(textView) else { return takeSoon() }
            let selection = Self.selection(textView.selectedRange)
            guard selection != parent.editing.selection else { return }
            change { note in
                note.select(YapNoteSelection(
                    screen.place(selection.start, in: note), screen.place(selection.end, in: note)
                ))
            }
        }

        private func takeWhatWasTyped() {
            guard let view, !isRendering, view.markedTextRange == nil else { return }
            let proposed = proposed
            self.proposed = nil
            if !isAsShown(view) {
                // `parent` can be behind the note: words were heard and SwiftUI has not said so
                // yet. Where this goes is worked out with the note itself.
                let text = view.text ?? "", selection = Self.selection(view.selectedRange)
                change(isTaken: true) { screen.take(text, proposed: proposed, selection: selection, into: &$0) }
            } else if isLate {
                // Nothing came of it. What happened meanwhile can be shown now.
                render(parent.editing, isTaken: true)
            }
        }

        /// Takes in what is there once UIKit is done with it. It does not always say when an input
        /// method lets go of its words.
        func takeSoon() {
            guard !isTaking else { return }
            isTaking = true
            DispatchQueue.main.async { [weak self] in
                self?.isTaking = false
                self?.takeWhatWasTyped()
            }
        }

        /// Has the input method let go of the words it holds, and takes them in.
        func finishComposing() {
            if let view, view.markedTextRange != nil { view.unmarkText() }
            takeWhatWasTyped()
        }

        private func isAsShown(_ textView: UITextView) -> Bool { (textView.text ?? "").noteUnits == screen.units }

        func change(isTaken: Bool = false, _ work: (inout YapNoteEditing) -> Void) {
            // Shown at once, and not when SwiftUI gets round to it: the next letter may be
            // there before that.
            guard let editing = parent.edit(work) else { return }
            render(editing, isTaken: isTaken)
        }

        func tick(at place: Int) {
            guard let view else { return }
            // The box is where it is on screen now. In the note it can be further along, and what
            // was being typed goes in before it.
            var shown = screen
            finishComposing()
            var place = place, isDone = false
            change { note in
                place = shown.place(place, in: note)
                isDone = note.tick(at: place)
            }
            view.popBox(at: place)
            parent.onTick(isDone)
        }

        private static func selection(_ range: NSRange) -> YapNoteSelection {
            YapNoteSelection(range.location, range.location + range.length)
        }

        // MARK: To the screen

        func update(_ next: YapNoteTextView) {
            parent = next
            render(next.editing)
        }

        /// - Parameter isTaken: what is typed in the text view is in `editing` already.
        func render(_ editing: YapNoteEditing, isFirst: Bool = false, isTaken: Bool = false) {
            guard let view, !isRendering else { return }
            parent.editing = editing
            let isNew = isFirst || screen.id != editing.id
            if !isNew {
                screen.follow(editing)
                // An input method is at it. `screen` stays as it is, so that its words can be told
                // from what happens to the note until it is done.
                isLate = true
                guard view.markedTextRange == nil else { return }
                // It has only just let go: its words go in before anything is put over them.
                guard isTaken || isAsShown(view) else { return takeSoon() }
            }
            // A box can be ticked far from the cursor. The page follows a cursor that moved, and
            // otherwise stays where it was scrolled to.
            let isMoved = screen.show(editing)
            isLate = false
            if !isNew, !isMoved { view.holdStill() }
            isRendering = true
            defer { isRendering = false }
            let cursor = view.selectedRange

            if let edit = YapNoteEdit.between(view.text ?? "", editing.units) {
                view.inputDelegate?.textWillChange(view)
                view.textStorage.replaceCharacters(
                    in: NSRange(location: edit.start, length: edit.end - edit.start), with: edit.text
                )
                view.inputDelegate?.textDidChange(view)
            }
            view.show(editing, on: parent.paper, look: YapNoteLook(paper: parent.paper))
            let range = NSRange(
                location: editing.selection.start, length: editing.selection.end - editing.selection.start
            )
            if view.selectedRange != range { view.selectedRange = range }
            // Where the keyboard put it, UIKit scrolls by itself.
            if !isNew, isMoved, cursor != range { view.followCursor() }
            view.typingAttributes = view.attributes(for: editing.styles)

            if isNew {
                sweepCount = editing.sweepCount
            } else if sweepCount != editing.sweepCount {
                sweepCount = editing.sweepCount
                if let swept = editing.swept, !UIAccessibility.isReduceMotionEnabled { view.sweep(swept) }
            }
        }
    }
}

extension YapNoteTextView.Coordinator: YapNoteUndoOwner {
    var canUndoNote: Bool { parent.editing.canUndo }
    var canRedoNote: Bool { parent.editing.canRedo }
    func undoNote() { change { $0.undo() } }
    func redoNote() { change { $0.redo() } }
}

// MARK: - Undo

@MainActor
protocol YapNoteUndoOwner: AnyObject {
    var canUndoNote: Bool { get }
    var canRedoNote: Bool { get }
    func undoNote()
    func redoNote()
}

/// Shake, three fingers and ⌘Z go the note's own way back, which takes the formatting along. The
/// text view's would put back words the note no longer has.
final class YapNoteUndoManager: UndoManager {
    weak var owner: YapNoteUndoOwner?

    override init() {
        super.init()
        disableUndoRegistration()
    }

    override var isUndoRegistrationEnabled: Bool { false }
    override func enableUndoRegistration() {}
    override var canUndo: Bool { MainActor.assumeIsolated { owner?.canUndoNote ?? false } }
    override var canRedo: Bool { MainActor.assumeIsolated { owner?.canRedoNote ?? false } }
    override func undo() { MainActor.assumeIsolated { owner?.undoNote() } }
    override func redo() { MainActor.assumeIsolated { owner?.redoNote() } }
}

// MARK: - The Look

/// The fonts and paragraphs of a note, at the size of text the user reads at.
struct YapNoteLook: Equatable {
    /// How far a box and the words after it are apart from the edge.
    static let boxColumn: CGFloat = 28

    let paper: YapNotePaper
    let scale: CGFloat

    init(paper: YapNotePaper) {
        self.paper = paper
        // As much as is still a page on a phone.
        scale = min(UIFontMetrics(forTextStyle: .body).scaledValue(for: 1), 2)
    }

    var ink: UIColor { paper.text.uiColor }
    var accent: UIColor { paper.accent.uiColor }

    /// How big the letters of a line are.
    func size(_ styles: Set<YapNoteStyle>) -> CGFloat {
        (styles.contains(.title) ? 25 : styles.contains(.heading) ? 19 : 16) * scale
    }

    /// Room enough between lines for a thumb to tell their boxes apart.
    func lineHeight(_ styles: Set<YapNoteStyle>) -> CGFloat {
        (styles.contains(.title) ? 34 : styles.contains(.heading) ? 29 : 27) * scale
    }

    func font(_ styles: Set<YapNoteStyle>) -> UIFont {
        let isBold = styles.contains(.bold)
        let weight: UIFont.Weight = styles.contains(.title) ? (isBold ? .heavy : .bold)
            : styles.contains(.heading) ? (isBold ? .heavy : .semibold) : (isBold ? .bold : .regular)
        let font = UIFont.systemFont(ofSize: size(styles), weight: weight)
        guard styles.contains(.italic), let slanted = font.fontDescriptor.withSymbolicTraits(
            font.fontDescriptor.symbolicTraits.union(.traitItalic)
        ) else { return font }
        return UIFont(descriptor: slanted, size: 0)
    }

    /// The font of the box characters. The system's own draws "☑" as an emoji, which no colour
    /// hides.
    var boxFont: UIFont { UIFont(name: "AppleSymbols", size: 16 * scale) ?? .systemFont(ofSize: 16 * scale) }

    func paragraph(_ styles: Set<YapNoteStyle>, indent: CGFloat = 0) -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight(styles)
        paragraph.maximumLineHeight = lineHeight(styles)
        paragraph.headIndent = indent
        return paragraph
    }

    func attributes(_ styles: Set<YapNoteStyle>) -> [NSAttributedString.Key: Any] {
        var attributes: [NSAttributedString.Key: Any] = [.font: font(styles), .foregroundColor: ink]
        if styles.contains(.title) { attributes[.kern] = -0.3 * scale }
        if styles.contains(.underline) { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if styles.contains(.strike) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        // Not the marker: it is drawn behind the words.
        return attributes
    }

    func attributes(_ run: YapNoteRun) -> [NSAttributedString.Key: Any] {
        var attributes = attributes(run.styles)
        switch run.part {
        case .text:
            break
        case .marker:
            attributes[.foregroundColor] = accent
            attributes[.font] = font(run.styles.union([.bold]).subtracting([.italic]))
            attributes[.underlineStyle] = nil
            attributes[.strikethroughStyle] = nil
        case .box:
            // Only there to be copied: a box is drawn over it.
            let width = ("☐ " as NSString).size(withAttributes: [.font: boxFont]).width
            attributes = [.font: boxFont, .foregroundColor: UIColor.clear, .kern: (Self.boxColumn * scale - width) / 2]
        case .doneText:
            attributes[.foregroundColor] = ink.withAlphaComponent(0.5)
            attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        return attributes
    }
}

// MARK: - The Text View

/// A text view with a marker behind its words and boxes that can be ticked.
final class YapNoteUITextView: UITextView {
    let noteUndoManager = YapNoteUndoManager()
    var onTick: ((Int) -> Void)?
    var onToggle: ((YapNoteStyle) -> Void)?
    /// An input method let go of its words.
    var onComposed: (() -> Void)?

    private struct Box: Equatable {
        var place: Int
        var isDone: Bool
        var words: String
    }

    private var look: YapNoteLook?
    private var highlights: [YapNoteMark] = []
    private var boxes: [Box] = []
    private let markerView = UIView()
    private var strokes: [CALayer] = []
    private var boxViews: [YapNoteTickBox] = []
    private let titleHint = UILabel()
    private let bodyHint = UILabel()

    /// Takes the keyboard as soon as it is on screen, once.
    var startsWriting = false

    override var undoManager: UndoManager? { noteUndoManager }

    private var isHeldStill = false

    /// UIKit scrolls to the cursor after every change of the text, wherever that was. Not in this
    /// turn.
    func holdStill() {
        guard !isHeldStill else { return }
        isHeldStill = true
        DispatchQueue.main.async { [weak self] in self?.isHeldStill = false }
    }

    /// Scrolls to the cursor, or to the end of what is selected. `scrollRangeToVisible` does not
    /// go anywhere for a cursor.
    func followCursor() {
        isHeldStill = false
        layoutIfNeeded()
        guard let end = selectedTextRange?.end else { return }
        let caret = caretRect(for: end)
        guard caret.minY.isFinite, caret.height.isFinite else { return }
        scrollRectToVisible(caret.insetBy(dx: 0, dy: -8), animated: false)
    }

    override func setContentOffset(_ offset: CGPoint, animated: Bool) {
        if isHeldStill, animated { return }
        super.setContentOffset(offset, animated: animated)
    }

    override func scrollRectToVisible(_ rect: CGRect, animated: Bool) {
        guard !isHeldStill else { return }
        super.scrollRectToVisible(rect, animated: animated)
    }

    override func unmarkText() {
        super.unmarkText()
        onComposed?()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard startsWriting, window != nil else { return }
        startsWriting = false
        // Not in the middle of being put there.
        DispatchQueue.main.async { [weak self] in self?.becomeFirstResponder() }
    }

    /// The text itself. The layout manager only points to it.
    private let content = NSTextContentStorage()

    /// With TextKit 2, put together here: `init(usingTextLayoutManager:)` does not run the
    /// initializer of a subclass, and leaves everything above unset.
    init() {
        let manager = NSTextLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        manager.textContainer = container
        content.addTextLayoutManager(manager)
        super.init(frame: .zero, textContainer: container)
        setUp()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func setUp() {
        backgroundColor = .clear
        textContainerInset = UIEdgeInsets(top: 6, left: 22, bottom: 24, right: 22)
        textContainer.lineFragmentPadding = 0
        alwaysBounceVertical = true
        keyboardDismissMode = .interactive
        autocapitalizationType = .sentences
        allowsEditingTextAttributes = false
        adjustsFontForContentSizeCategory = false
        accessibilityIdentifier = "note_text"
        accessibilityLabel = "Note"

        markerView.isUserInteractionEnabled = false
        insertSubview(markerView, at: 0)
        titleHint.text = "Title"
        bodyHint.text = "Write something"
        for hint in [titleHint, bodyHint] {
            hint.isUserInteractionEnabled = false
            hint.isAccessibilityElement = false
            addSubview(hint)
        }
    }

    func attributes(for styles: Set<YapNoteStyle>) -> [NSAttributedString.Key: Any] {
        guard let look else { return [:] }
        var attributes = look.attributes(styles)
        attributes[.paragraphStyle] = look.paragraph(styles)
        return attributes
    }

    /// Paints the note, where it does not look that way already.
    func show(_ editing: YapNoteEditing, on paper: YapNotePaper, look: YapNoteLook) {
        let isNewLook = look != self.look
        self.look = look
        let units = editing.units
        let runs = editing.runs
        var nextBoxes: [Box] = []
        var index = 0

        textStorage.beginEditing()
        YapNoteText.eachLine(units) { start, end in
            let lineBreak = min(end + 1, units.count)
            guard lineBreak > start else { return }
            while index < runs.count, runs[index].end <= start { index += 1 }
            let line = runs[index...].prefix { $0.start < lineBreak }
            guard let first = line.first else { return }
            var indent: CGFloat = 0
            switch first.part {
            case .box(let isDone):
                indent = YapNoteLook.boxColumn * look.scale
                nextBoxes.append(Box(
                    place: start, isDone: isDone, words: String(decoding: units[min(start + 2, end)..<end], as: UTF16.self)
                ))
            case .marker:
                let marker = String(decoding: units[start..<min(first.end, end)], as: UTF16.self) as NSString
                indent = ceil(marker.size(withAttributes: look.attributes(first)).width)
            case .text, .doneText:
                break
            }
            let paragraph = look.paragraph(first.styles, indent: indent)
            for run in line {
                var attributes = look.attributes(run)
                attributes[.paragraphStyle] = paragraph
                let from = max(run.start, start)
                paint(attributes, in: NSRange(location: from, length: min(run.end, lineBreak) - from))
            }
        }
        textStorage.endEditing()

        let marks = editing.marks.filter { $0.style == .highlight }
        if marks != highlights || nextBoxes != boxes || isNewLook { setNeedsLayout() }
        highlights = marks
        boxes = nextBoxes
        tintColor = look.accent
        if isNewLook {
            titleHint.font = look.font([.title])
            titleHint.textColor = look.ink.withAlphaComponent(0.32)
            bodyHint.font = look.font([])
            bodyHint.textColor = look.ink.withAlphaComponent(0.45)
        }
        if titleHint.isHidden == editing.titleIsEmpty || bodyHint.isHidden == editing.bodyIsEmpty { setNeedsLayout() }
        titleHint.isHidden = !editing.titleIsEmpty
        bodyHint.isHidden = !editing.bodyIsEmpty
    }

    /// Sets the attributes only where they are others: what is set is laid out again.
    private func paint(_ attributes: [NSAttributedString.Key: Any], in range: NSRange) {
        guard range.length > 0, NSMaxRange(range) <= textStorage.length else { return }
        var same = NSRange()
        let now = textStorage.attributes(at: range.location, longestEffectiveRange: &same, in: range)
        guard same != range || !(now as NSDictionary).isEqual(to: attributes) else { return }
        textStorage.setAttributes(attributes, range: range)
    }

    // MARK: Behind and over the words

    override func layoutSubviews() {
        super.layoutSubviews()
        placeDecorations()
    }

    /// One line's worth of a stretch of text: where it is, and where its letters stand.
    private struct Segment {
        var frame: CGRect
        var baseline: CGFloat
    }

    /// The part of the text that is laid out: what is on screen, and a little around it.
    private var shownRange: Range<Int>? {
        guard let manager = textLayoutManager, let shown = manager.textViewportLayoutController.viewportRange else {
            return nil
        }
        let start = manager.offset(from: manager.documentRange.location, to: shown.location)
        let end = manager.offset(from: manager.documentRange.location, to: shown.endLocation)
        return start <= end ? start..<end : nil
    }

    private func segments(_ start: Int, _ end: Int) -> [Segment] {
        guard let manager = textLayoutManager,
              let from = manager.location(manager.documentRange.location, offsetBy: start),
              let to = manager.location(manager.documentRange.location, offsetBy: end),
              let range = NSTextRange(location: from, end: to) else { return [] }
        var found: [Segment] = []
        manager.enumerateTextSegments(in: range, type: .standard, options: [.rangeNotRequired]) { _, frame, baseline, _ in
            if frame.width > 0 {
                let frame = frame.offsetBy(dx: textContainerInset.left, dy: textContainerInset.top)
                found.append(Segment(frame: frame, baseline: frame.minY + baseline))
            }
            return true
        }
        return found
    }

    private func placeDecorations() {
        guard let look else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let shown = shownRange ?? 0..<textStorage.length
        placeStrokes(look, shown)
        placeBoxes(look, shown)
        if !titleHint.isHidden { place(titleHint, at: beginningOfDocument) }
        if !bodyHint.isHidden { place(bodyHint, at: endOfDocument) }
    }

    private func place(_ hint: UILabel, at position: UITextPosition) {
        let caret = caretRect(for: position)
        guard caret.minY.isFinite, caret.height.isFinite else { return }
        let height = ceil(hint.font.lineHeight)
        hint.frame = CGRect(
            x: textContainerInset.left, y: caret.maxY - height,
            width: max(bounds.width - textContainerInset.left - textContainerInset.right, 0), height: height
        )
    }

    private func placeStrokes(_ look: YapNoteLook, _ shown: Range<Int>) {
        var frames: [CGRect] = []
        for mark in highlights where mark.start < shown.upperBound && mark.end > shown.lowerBound {
            let start = max(mark.start, shown.lowerBound), end = min(mark.end, shown.upperBound, textStorage.length)
            guard end > start else { continue }
            for segment in segments(start, end) { frames.append(stroke(around: segment, look: look, at: start)) }
        }
        while strokes.count < frames.count {
            let layer = CALayer()
            layer.anchorPoint = CGPoint(x: 0, y: 0.5)
            layer.cornerRadius = 5
            layer.cornerCurve = .continuous
            markerView.layer.addSublayer(layer)
            strokes.append(layer)
        }
        for (index, layer) in strokes.enumerated() {
            layer.isHidden = index >= frames.count
            guard index < frames.count else {
                layer.removeAllAnimations()
                continue
            }
            layer.backgroundColor = look.paper.highlight.uiColor.cgColor
            layer.bounds = CGRect(origin: .zero, size: frames[index].size)
            layer.position = CGPoint(x: frames[index].minX, y: frames[index].midY)
        }
        sendSubviewToBack(markerView)
    }

    /// As tall as the letters it is behind, whatever the height of their line.
    private func stroke(around segment: Segment, look: YapNoteLook, at place: Int) -> CGRect {
        let font = textStorage.attribute(.font, at: place, effectiveRange: nil) as? UIFont
        let letters = font?.pointSize ?? look.size([])
        let top = segment.baseline - letters * 0.86
        return CGRect(
            x: segment.frame.minX - 3, y: top, width: segment.frame.width + 6, height: letters * 1.16
        )
    }

    /// Draws the marker over a stretch again, one line after another, as a hand would.
    func sweep(_ mark: YapNoteMark) {
        setNeedsLayout()
        layoutIfNeeded()
        guard let look else { return }
        let swept = segments(mark.start, min(mark.end, textStorage.length)).map { stroke(around: $0, look: look, at: mark.start) }
        guard !swept.isEmpty else { return }
        let each = 0.26 / Double(swept.count)
        for (index, frame) in swept.enumerated() {
            // The stroke this line is part of: it may have been marked a little already.
            guard let layer = strokes.first(where: {
                !$0.isHidden && abs($0.position.y - frame.midY) < 1 && $0.frame.minX <= frame.minX + 1 && $0.frame.maxX >= frame.maxX - 1
            }) else { continue }
            let animation = CABasicAnimation(keyPath: "bounds.size.width")
            animation.fromValue = 0
            animation.toValue = layer.bounds.width
            animation.duration = each
            animation.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + each * Double(index)
            animation.fillMode = .backwards
            animation.timingFunction = CAMediaTimingFunction(name: swept.count == 1 ? .easeInEaseOut : .linear)
            layer.add(animation, forKey: "sweep")
        }
    }

    private func placeBoxes(_ look: YapNoteLook, _ shown: Range<Int>) {
        let visible = boxes.filter { shown.lowerBound <= $0.place && $0.place < shown.upperBound }
        while boxViews.count < visible.count {
            let box = YapNoteTickBox()
            box.addAction(UIAction { [weak self, weak box] _ in
                guard let box else { return }
                self?.onTick?(box.place)
            }, for: .touchUpInside)
            addSubview(box)
            boxViews.append(box)
        }
        for (index, view) in boxViews.enumerated() {
            guard index < visible.count, let segment = segments(visible[index].place, visible[index].place + 1).first else {
                view.isHidden = true
                continue
            }
            view.isHidden = false
            // Level with the middle of the small letters beside it.
            let middle = segment.baseline - 5.4 * look.scale
            view.show(
                place: visible[index].place, isDone: visible[index].isDone, look: look,
                centre: CGPoint(x: segment.frame.minX + YapNoteTickBox.side * look.scale / 2 + 1, y: middle),
                lineHeight: look.lineHeight([])
            )
        }
    }

    func popBox(at place: Int) {
        layoutIfNeeded()
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        let start = YapNoteText.lineStart(text ?? "", place)
        boxViews.first { !$0.isHidden && $0.place == start }?.pop()
    }

    // MARK: Accessibility & keys

    /// The boxes are drawn, so VoiceOver is told of them here.
    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            boxes.prefix(30).map { box in
                let words = box.words.trimmingCharacters(in: .whitespaces)
                let name = "\(box.isDone ? "Untick" : "Tick") \(words.isEmpty ? "empty item" : words)"
                return UIAccessibilityCustomAction(name: name) { [weak self] _ in
                    self?.onTick?(box.place)
                    return true
                }
            }
        }
        set {}
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(toggleBoldface(_:)), #selector(toggleItalics(_:)), #selector(toggleUnderline(_:)):
            return selectedRange.length > 0
        default:
            return super.canPerformAction(action, withSender: sender)
        }
    }

    override func toggleBoldface(_ sender: Any?) { onToggle?(.bold) }
    override func toggleItalics(_ sender: Any?) { onToggle?(.italic) }
    override func toggleUnderline(_ sender: Any?) { onToggle?(.underline) }
}

// MARK: - A Box

/// A box at the start of a line, with a small burst as it is ticked.
private final class YapNoteTickBox: UIControl {
    static let side: CGFloat = 18
    private static let popTime: CFTimeInterval = 0.52

    private(set) var place = 0
    private var isDone = false
    private var look: YapNoteLook?
    private var lineHeight: CGFloat = 27
    /// How far it is through changing, 0 to 1.
    private var progress: CGFloat = 1
    private var link: CADisplayLink?
    private var startedAt: CFTimeInterval = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        // The text view speaks for it.
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(place: Int, isDone: Bool, look: YapNoteLook, centre: CGPoint, lineHeight: CGFloat) {
        if self.place != place { finish() }
        if self.isDone != isDone || self.look != look { setNeedsDisplay() }
        self.place = place
        self.isDone = isDone
        self.look = look
        self.lineHeight = lineHeight
        // Room for the burst around it.
        let room = 56 * look.scale
        bounds = CGRect(x: 0, y: 0, width: room, height: room)
        center = centre
    }

    /// As much of it as a thumb may take for the box: its line, and none of the words.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let scale = look?.scale ?? 1
        return abs(point.y - bounds.midY) <= lineHeight / 2 && point.x < bounds.midX + 18 * scale
    }

    /// A tap here is for the box. The text view still scrolls from it.
    override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        recognizer is UIPanGestureRecognizer
    }

    func pop() {
        finish()
        progress = 0
        startedAt = CACurrentMediaTime()
        // The link holds on to its target. It is gone after half a second.
        let link = CADisplayLink(target: self, selector: #selector(step))
        link.add(to: .main, forMode: .common)
        self.link = link
        setNeedsDisplay()
    }

    @objc private func step() {
        progress = min(CGFloat((CACurrentMediaTime() - startedAt) / Self.popTime), 1)
        if progress >= 1 { finish() }
        setNeedsDisplay()
    }

    private func finish() {
        link?.invalidate()
        link = nil
        progress = 1
    }

    override func willMove(toWindow window: UIWindow?) {
        super.willMove(toWindow: window)
        if window == nil { finish() }
    }

    override func draw(_ rect: CGRect) {
        guard let look, let context = UIGraphicsGetCurrentContext() else { return }
        let side = Self.side * look.scale
        let t = progress
        let centre = CGPoint(x: bounds.midX, y: bounds.midY)
        // Squeezed, then sprung a little past its size.
        let spring = t >= 1 ? 1 : 1 - 0.34 * cos(t * .pi * 2.6) * (1 - t) * (1 - t)
        let changed = min(t / 0.35, 1)
        let filled = isDone ? changed : 1 - changed
        let corner = side * (0.32 + 0.18 * filled)

        func square(_ size: CGFloat) -> UIBezierPath {
            UIBezierPath(
                roundedRect: CGRect(x: centre.x - size / 2, y: centre.y - size / 2, width: size, height: size),
                cornerRadius: corner * size / side
            )
        }
        if filled < 1 {
            let outline = square(side * spring - 1.8)
            outline.lineWidth = 1.8
            look.ink.withAlphaComponent(0.6).setStroke()
            outline.stroke()
        }
        if filled > 0 {
            look.accent.withAlphaComponent(filled).setFill()
            square(side * spring * (0.4 + 0.6 * filled)).fill()
        }
        let drawn = isDone ? min(max((t - 0.15) / 0.3, 0), 1) : 0
        if drawn > 0 {
            context.saveGState()
            context.translateBy(x: centre.x, y: centre.y)
            context.scaleBy(x: spring, y: spring)
            let tick = CGMutablePath()
            tick.move(to: CGPoint(x: -side * 0.23, y: side * 0.03))
            tick.addLine(to: CGPoint(x: -side * 0.07, y: side * 0.19))
            tick.addLine(to: CGPoint(x: side * 0.24, y: -side * 0.16))
            let shape = CAShapeLayer()
            shape.path = tick
            shape.strokeEnd = drawn
            shape.fillColor = nil
            shape.strokeColor = look.paper.accent.ink.uiColor.cgColor
            shape.lineWidth = 2.2 * look.scale
            shape.lineCap = .round
            shape.lineJoin = .round
            shape.render(in: context)
            context.restoreGState()
        }
        guard isDone, t < 1 else { return }
        let out = 1 - (1 - t) * (1 - t)
        look.accent.withAlphaComponent(1 - t).setFill()
        for index in 0..<8 {
            let isBig = index.isMultiple(of: 2)
            let angle = CGFloat(index) * .pi / 4 + 0.3
            let far = side * (0.6 + (isBig ? 0.75 : 0.5) * out)
            let radius = (isBig ? 2.2 : 1.5) * look.scale * (1 - t)
            UIBezierPath(
                arcCenter: CGPoint(x: centre.x + cos(angle) * far, y: centre.y + sin(angle) * far),
                radius: radius, startAngle: 0, endAngle: 2 * .pi, clockwise: true
            ).fill()
        }
    }
}
