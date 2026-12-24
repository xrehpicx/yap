import AppKit

/// Menu bar glyphs, drawn in code so they stay crisp at every scale and tint with the menu bar.
/// Every state is "something flowing into a text cursor", like the HUD: sound bars at rest,
/// the same bars punched out of a solid tile while listening, dots while transcribing, the
/// caret turned into an exclamation mark when something needs fixing, and the resting glyph
/// dimmed, like any inactive menu bar item, while Yap is switched off.
enum MenuBarIcon {
    enum State {
        case idle, recording, transcribing, attention, off
    }

    /// Dot & Ring badge above the sound bars for Nearby Ambient presence:
    /// - `.listening`: filled dot when someone nearby has Always-On Ambient active and you aren't muted.
    /// - `.muted`: hollow ring when you're muted from all nearby Ambient listeners.
    enum NearbyAmbientBadge: Equatable {
        case none, listening, muted
    }

    static func image(for state: State, nearbyAmbient: NearbyAmbientBadge = .none, hasUnread: Bool = false) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            if let context = NSGraphicsContext.current?.cgContext {
                draw(state, nearbyAmbient: nearbyAmbient, in: context)
                // Something new in Chats: a dot, and never from whom or how much.
                if hasUnread { context.fillEllipse(in: CGRect(x: 1, y: 1, width: 3.6, height: 3.6)) }
            }
            return true
        }
        image.isTemplate = true
        switch nearbyAmbient {
        case .none:
            image.accessibilityDescription = "Yap"
        case .listening:
            image.accessibilityDescription = "Yap — Someone nearby is listening in Ambient"
        case .muted:
            image.accessibilityDescription = "Yap — Muted from nearby Ambient"
        }
        if hasUnread { image.accessibilityDescription = (image.accessibilityDescription ?? "Yap") + ", unread chats" }
        return image
    }

    private static let caret = CGRect(x: 13.3, y: 2.5, width: 1.9, height: 13)
    private static let barHeights: [CGFloat] = [3.5, 7.0, 10.0, 5.5]

    static func draw(_ state: State, nearbyAmbient: NearbyAmbientBadge = .none, in context: CGContext) {
        let marks = CGMutablePath()
        if state == .transcribing {
            for index in 0..<3 {
                marks.addEllipse(in: CGRect(x: 3.1 + CGFloat(index) * 2.9, y: caret.midY - 0.9, width: 1.8, height: 1.8))
            }
        } else {
            for (index, height) in barHeights.enumerated() {
                let bar = CGRect(x: 3 + CGFloat(index) * 2.2, y: caret.midY - height / 2, width: 1.4, height: height)
                marks.addRoundedRect(in: bar, cornerWidth: 0.7, cornerHeight: 0.7)
            }
        }
        if state == .attention {
            let stem = CGRect(x: caret.minX, y: caret.minY + 3.6, width: caret.width, height: caret.height - 3.6)
            marks.addRoundedRect(in: stem, cornerWidth: 0.95, cornerHeight: 0.95)
            marks.addEllipse(in: CGRect(x: caret.midX - 1.15, y: caret.minY - 0.2, width: 2.3, height: 2.3))
        } else {
            marks.addRoundedRect(in: caret, cornerWidth: 0.95, cornerHeight: 0.95)
        }

        // Dot & Ring Nearby Ambient presence badge in top-left above the sound bars.
        // Added to `marks` so it automatically respects `.off` dimming and punches out cleanly on `.recording`.
        let badgeCenter = CGPoint(x: 3.1, y: 15.0)
        switch nearbyAmbient {
        case .none:
            break
        case .listening:
            let r: CGFloat = 1.75
            marks.addEllipse(in: CGRect(x: badgeCenter.x - r, y: badgeCenter.y - r, width: r * 2, height: r * 2))
        case .muted:
            let r: CGFloat = 1.35
            let ring = CGPath(
                ellipseIn: CGRect(x: badgeCenter.x - r, y: badgeCenter.y - r, width: r * 2, height: r * 2),
                transform: nil
            )
            let stroked = ring.copy(strokingWithWidth: 0.9, lineCap: .round, lineJoin: .round, miterLimit: 2)
            marks.addPath(stroked)
        }

        context.setFillColor(NSColor.black.cgColor)
        if state == .off { context.setAlpha(0.4) }
        if state == .recording {
            let tile = CGRect(x: 0.5, y: 0.5, width: 17, height: 17)
            context.addPath(CGPath(roundedRect: tile, cornerWidth: 4, cornerHeight: 4, transform: nil))
            context.fillPath()
            context.setBlendMode(.clear)
        }
        context.addPath(marks)
        context.fillPath()
        context.setBlendMode(.normal)
    }
}

/// Small colored dot used as the status line's image in the menu.
enum StatusDot {
    static func image(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1.5, dy: 1.5)).fill()
            return true
        }
    }
}
