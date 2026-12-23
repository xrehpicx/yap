import AppKit
import ApplicationServices

// MARK: - Where the text caret is

/// Finds the text caret in the focused element. It answers only when the element itself says where
/// the caret is and the answer makes sense; anything else is nil, and the pill keeps its own place
/// at the bottom of the screen. All rectangles here are Quartz ones, from the top left of the
/// primary display.
enum CaretBounds {
    enum Answer: Equatable {
        case at(CGRect)
        /// No caret, or none that is believed.
        case none
        /// A password field has the keyboard, or secure keyboard entry is on.
        case secure

        var rect: CGRect? {
            if case .at(let rect) = self { return rect }
            return nil
        }
    }

    /// Apps that draw their own text and report a caret that stays on a hidden field, if any.
    static func isKnownUnreliable(bundleID: String?) -> Bool {
        bundleID.map(TypingCaretLocator.proactiveTier3BundleIDs.contains) ?? false
    }

    /// The caret, or the end of the selection. Never asks a password field for anything but its
    /// role, and asks nothing at all while secure keyboard entry is on.
    static func caret(
        _ reader: ScreenContext.SelectionReader, windowFrame: CGRect?, secureInput: () -> Bool
    ) -> Answer {
        guard !secureInput() else { return .secure }
        let subrole = reader.attribute(kAXSubroleAttribute)
        let role = reader.attribute(kAXRoleAttribute).value as? String
        guard !CaretTargetRules.isSecure(role: role, subrole: subrole.value as? String) else { return .secure }
        // A field that will not say what it is could be a password field.
        guard let role, !role.isEmpty, ScreenContext.isAnswered(subrole),
              !PhoneSyncPasteTarget.neverInputRoles.contains(role),
              let selection = range(reader.attribute(kAXSelectedTextRangeAttribute))
        else { return .none }
        let areas = [windowFrame, frame(reader)].compactMap { $0 }.filter { !$0.isEmpty }
        guard !areas.isEmpty else { return .none }

        let end = selection.location + selection.length
        let visible = range(reader.attribute(kAXVisibleCharacterRangeAttribute)).flatMap { $0.length > 0 ? $0 : nil }
        for location in selection.length > 0 ? [end, selection.location] : [end] {
            if let visible, location < visible.location || location > visible.location + visible.length { continue }
            if let found = caret(at: location, reader, inside: areas) {
                // Entry may have become secure while the field was answering.
                return secureInput() ? .secure : .at(found)
            }
        }
        return .none
    }

    /// The caret before character `location`. Several apps have no rectangle for an empty range, so
    /// the characters on either side are asked next.
    private static func caret(
        at location: Int, _ reader: ScreenContext.SelectionReader, inside areas: [CGRect]
    ) -> CGRect? {
        func usable(_ rect: CGRect) -> CGRect? {
            areas.allSatisfy { TypingCoordinateMapper.isValidCaretRect(rect, windowFrameQuartz: $0) }
                ? CGRect(x: rect.minX, y: rect.minY, width: 1, height: rect.height) : nil
        }
        if let empty = bounds(reader, location, 0), let found = usable(empty) { return found }
        // A character wider than this is a line break, which reaches to the end of its line, or
        // the rectangle is not the character's at all.
        let widest: CGFloat = 72
        if let next = bounds(reader, location, 1),
           next.width <= widest || isLineBreak(string(reader, location)) {
            if let found = usable(CGRect(x: next.minX, y: next.minY, width: 0, height: next.height)) { return found }
        }
        if location > 0, let before = string(reader, location - 1), !isLineBreak(before),
           let previous = bounds(reader, location - 1, 1), previous.width <= widest {
            return usable(CGRect(x: previous.maxX, y: previous.minY, width: 0, height: previous.height))
        }
        return nil
    }

    private static func isLineBreak(_ text: String?) -> Bool {
        text?.unicodeScalars.contains(where: CharacterSet.newlines.contains) ?? false
    }

    private static func range(_ answer: ScreenContext.SelectionReader.Answer) -> CFRange? {
        guard answer.error == .success, let value = answer.value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0,
              range.location <= Int.max - range.length
        else { return nil }
        return range
    }

    private static func bounds(_ reader: ScreenContext.SelectionReader, _ location: Int, _ length: Int) -> CGRect? {
        var range = CFRange(location: location, length: length)
        guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
        let answer = reader.parameterized(kAXBoundsForRangeParameterizedAttribute, parameter)
        guard answer.error == .success, let value = answer.value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        return AXValueGetValue(value as! AXValue, .cgRect, &rect) ? rect : nil
    }

    private static func string(_ reader: ScreenContext.SelectionReader, _ location: Int) -> String? {
        var range = CFRange(location: location, length: 1)
        guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
        return reader.parameterized(kAXStringForRangeParameterizedAttribute, parameter).value as? String
    }

    static func frame(_ reader: ScreenContext.SelectionReader) -> CGRect? {
        guard let position = reader.attribute(kAXPositionAttribute).value, CFGetTypeID(position) == AXValueGetTypeID(),
              let extent = reader.attribute(kAXSizeAttribute).value, CFGetTypeID(extent) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(extent as! AXValue, .cgSize, &size)
        else { return nil }
        return CGRect(origin: origin, size: size)
    }

    // MARK: This Mac

    /// The caret of the app `pid`, in AppKit coordinates. Asks another process, so off the main thread.
    static func caret(ofApp pid: pid_t, primaryHeight: CGFloat) -> Answer {
        guard !SecureInput.isOn else { return .secure }
        guard AXIsProcessTrusted() else { return .none }
        ScreenContext.enableElectronAccessibility(pid: pid)
        guard let element = Inserter.captureFocusedElement(for: pid, timeout: 0.1) else { return .none }
        return caret(of: element, primaryHeight: primaryHeight)
    }

    static func caret(of element: AXUIElement, primaryHeight: CGFloat) -> Answer {
        guard primaryHeight > 0 else { return .none }
        let reader = ScreenContext.SelectionReader.live(element, timeout: 0.1, budget: 0.25)
        let window = reader.attribute(kAXWindowAttribute).value.flatMap { value -> CGRect? in
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return frame(.live(value as! AXUIElement, timeout: 0.1, budget: 0.1))
        }
        let answer = caret(reader, windowFrame: window, secureInput: { SecureInput.isOn })
        return answer.rect.map { .at(TypingCoordinateMapper.quartzToAppKit($0, primaryScreenHeight: primaryHeight)) } ?? answer
    }

    /// The caret in Yap's own window, which is asked directly: accessibility would wait for the
    /// main thread this runs on.
    static func ownCaret() -> Answer {
        let focused = NSApp?.keyWindow?.firstResponder as? NSTextView
        guard !SecureInput.isOn, !((focused?.delegate as? NSView) is NSSecureTextField) else { return .secure }
        guard let view = focused, view.isEditable, let window = view.window else { return .none }
        let selection = view.selectedRange()
        guard selection.location != NSNotFound else { return .none }
        let rect = view.firstRect(
            forCharacterRange: NSRange(location: NSMaxRange(selection), length: 0), actualRange: nil)
        return TypingCoordinateMapper.isValidCaretRect(rect, windowFrameQuartz: window.frame) ? .at(rect) : .none
    }
}

// MARK: - Where the capsule goes

/// A place beside the caret for a floating capsule, in AppKit coordinates.
struct CaretPlacement: Equatable {
    /// Which side of the line the capsule is on.
    enum Side { case below, above }
    /// Which end of the capsule is at the caret.
    enum Edge { case leading, trailing }

    struct Display: Equatable {
        var frame: CGRect
        var visibleFrame: CGRect
    }

    /// Room around the card inside its window, for its shadow.
    static let margin: CGFloat = 12
    /// Between the line of text and the card.
    static let gap: CGFloat = 6
    /// From the window's side to the middle of the capsule's first element, which lines up with the caret.
    static let lead: CGFloat = 24

    let frame: CGRect
    let side: Side
    let edge: Edge

    /// Beneath the caret, or above it when there is no room, inside the visible part of the display
    /// the caret is on. Nil when it is on no display, or would cover the line being written.
    static func beside(caret: CGRect, size: CGSize, displays: [Display]) -> CaretPlacement? {
        let middle = CGPoint(x: caret.midX, y: caret.midY)
        guard let visible = displays.first(where: { $0.frame.contains(middle) })?.visibleFrame,
              size.width <= visible.width, size.height <= visible.height
        else { return nil }

        let below = caret.minY - gap + margin - size.height
        let above = caret.maxY + gap - margin
        let side: Side
        if below >= visible.minY {
            side = .below
        } else if above + size.height <= visible.maxY {
            side = .above
        } else {
            return nil
        }
        let edge: Edge = caret.midX - lead + size.width <= visible.maxX ? .leading : .trailing
        let x = edge == .leading ? caret.midX - lead : caret.midX + lead - size.width
        let y = side == .below ? below : above
        return CaretPlacement(
            frame: CGRect(
                x: round(min(max(x, visible.minX), visible.maxX - size.width)),
                y: round(min(max(y, visible.minY), visible.maxY - size.height)),
                width: size.width, height: size.height),
            side: side, edge: edge)
    }

    static func displays() -> [Display] {
        NSScreen.screens.map { Display(frame: $0.frame, visibleFrame: $0.visibleFrame) }
    }
}
