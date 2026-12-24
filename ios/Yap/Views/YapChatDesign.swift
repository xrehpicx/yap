import SwiftUI
import UIKit
import YapCore
import YapMesh

// How Chats looks: yours is ink, theirs is paper, and orange is what is live and now, and the two ticks of a message
// that was read. Glass is what floats over the page. Before iOS 26 that is the thin material, and with Reduce
// Transparency a card.

enum YapChatPalette {
    /// `#121212` in Light and `#3A3A3D` in Dark; black and white themselves with Increase Contrast.
    static let mine = dynamic(0x121212, 0x3A3A3D, contrast: (0x000000, 0xFFFFFF))
    static let mineText = dynamic(0xF7F3EA, 0xF5F5F5, contrast: (0xFFFFFF, 0x000000))
    /// Under what is quiet in a bubble: the time, a strip. 4.5 to 1 on either.
    static let mineQuiet = dynamic(0xB9B5AC, 0xC9C9CC, contrast: (0xFFFFFF, 0x000000))
    static let theirsQuiet = dynamic(0x66635D, 0xA9A9AE, contrast: (0x000000, 0xFFFFFF))
    /// The ticks of a message that was read, in its bubble: `#FF5A1F`. With Increase Contrast the colour of its words.
    static let read = dynamic(0xFF5A1F, 0xFF5A1F, contrast: (0xFFFFFF, 0x000000))
    /// The same in the list, on paper, where the lighter orange is under 3 to 1: `#D4460E` in Light.
    static let readOnPaper = dynamic(0xD4460E, 0xFF5A1F, contrast: (0x000000, 0xFFFFFF))

    private static func dynamic(_ light: UInt32, _ dark: UInt32, contrast: (UInt32, UInt32)) -> Color {
        func color(_ hex: UInt32) -> UIColor {
            UIColor(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        return Color(uiColor: UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            if traits.accessibilityContrast == .high { return color(isDark ? contrast.1 : contrast.0) }
            return color(isDark ? dark : light)
        })
    }
}

enum YapChatMetrics {
    static let radius: CGFloat = 18
    /// How far the tail of a bubble stands out of it.
    static let tail: CGFloat = 5
    static let target: CGFloat = 44
    /// From the edge of the page to a bubble, and between the page and what floats over it.
    static let margin: CGFloat = 16
    /// Between two messages of one person, and before those of another.
    static let together: CGFloat = 2
    static let apart: CGFloat = 10
    /// Between the last message and the field: room to see that it is the last.
    static let foot: CGFloat = 24

    /// How wide a bubble may be. By the width alone: with the keyboard up any page is wider than it is high.
    static func bubble(_ page: CGSize) -> CGFloat { page.width * (page.width > 600 ? 0.6 : 0.78) }
}

/// Times, lengths and counts: the face of everything else, with figures that are all as wide as each other. The
/// codes that two people compare keep the typewriter face.
enum YapChatType {
    /// Under a message: the time, and "edited".
    static let footerSize: CGFloat = 11
    static var footer: Font { figures(footerSize, relativeTo: .caption2, limit: 1.3) }

    static func figures(_ size: CGFloat, _ weight: Font.Weight = .regular, relativeTo style: UIFont.TextStyle, limit: CGFloat) -> Font {
        .yap(size, weight, relativeTo: style, limit: limit).monospacedDigit()
    }
}

/// As wide as what is in it, and never wider than `maxWidth`. A frame with a largest width takes all of it: "ok"
/// would be a bubble with a page of nothing beside it, which a long press lifts along.
struct YapChatHug: Layout {
    let maxWidth: CGFloat

    private func offer(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: min(proposal.width ?? maxWidth, maxWidth), height: proposal.height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(offer(proposal)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: offer(ProposedViewSize(bounds.size)))
    }
}

extension View {
    func yapChatGlass<S: InsettableShape>(in shape: S, isInteractive: Bool = true) -> some View {
        modifier(YapChatGlass(shape: shape, isInteractive: isInteractive))
    }

    /// At least as large as a thumb.
    func yapChatTarget() -> some View {
        frame(minWidth: YapChatMetrics.target, minHeight: YapChatMetrics.target).contentShape(Rectangle())
    }
}

private struct YapChatGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    let isInteractive: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(YapEditorialPalette.card, in: shape)
                .overlay { shape.strokeBorder(YapEditorialPalette.hairline, lineWidth: 1) }
        } else if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(isInteractive), in: shape)
        } else {
            content.background(.ultraThinMaterial, in: shape)
                .overlay { shape.strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.5) }
        }
    }
}

/// Glass beside glass is drawn together.
struct YapChatGlassGroup<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        if #available(iOS 26.0, *) { GlassEffectContainer(spacing: 8) { content } } else { content }
    }
}

/// A bubble as Messages draws it: round all the way, and the last of those that one person sent one after the other
/// has a tail at the foot, on the sender's side. The tail is drawn beyond its frame, so every bubble of a burst
/// stands on the same line, with or without one.
struct YapChatBubbleShape: InsettableShape {
    let isMine: Bool
    let isFirst: Bool
    let isLast: Bool
    var inset: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let box = rect.insetBy(dx: inset, dy: inset)
        let radius = min(YapChatMetrics.radius - inset, box.height / 2, box.width / 2)
        guard isLast, box.height >= 30 else { return Path(roundedRect: box, cornerRadius: radius, style: .continuous) }
        // Drawn for a tail at the right, and turned over for one at the left.
        let (w, h) = (box.width, box.height), tail = YapChatMetrics.tail
        var path = Path()
        path.move(to: CGPoint(x: radius, y: 0))
        path.addLine(to: CGPoint(x: w - radius, y: 0))
        path.addArc(tangent1End: CGPoint(x: w, y: 0), tangent2End: CGPoint(x: w, y: radius), radius: radius)
        path.addLine(to: CGPoint(x: w, y: h - 11))
        // Down the side, out to the tip, and back under the bubble.
        path.addCurve(to: CGPoint(x: w + tail, y: h), control1: CGPoint(x: w, y: h - 4), control2: CGPoint(x: w + tail * 0.4, y: h - 0.5))
        path.addCurve(to: CGPoint(x: w - 9, y: h - 3.5), control1: CGPoint(x: w - 1, y: h + 0.4), control2: CGPoint(x: w - 5.5, y: h - 1))
        path.addCurve(to: CGPoint(x: w - radius - 2, y: h), control1: CGPoint(x: w - 12, y: h - 1), control2: CGPoint(x: w - radius + 2, y: h))
        path.addLine(to: CGPoint(x: radius, y: h))
        path.addArc(tangent1End: CGPoint(x: 0, y: h), tangent2End: CGPoint(x: 0, y: h - radius), radius: radius)
        path.addLine(to: CGPoint(x: 0, y: radius))
        path.addArc(tangent1End: CGPoint(x: 0, y: 0), tangent2End: CGPoint(x: radius, y: 0), radius: radius)
        path.closeSubpath()
        let turned = isMine ? CGAffineTransform.identity : CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -w, y: 0)
        return path.applying(turned.concatenating(CGAffineTransform(translationX: box.minX, y: box.minY)))
    }

    func inset(by amount: CGFloat) -> YapChatBubbleShape {
        var shape = self
        shape.inset += amount
        return shape
    }
}

/// The clock, the tick or the two ticks of `YapMeshTicks`, as high as `rect` and drawn from its leading edge.
struct YapChatTicks: Shape {
    let state: YapMeshDeliveryState

    func path(in rect: CGRect) -> Path {
        let unit = rect.height / YapMeshTicks.height
        func place(_ point: YapMeshTicks.Point) -> CGPoint { CGPoint(x: rect.minX + point.x * unit, y: rect.minY + point.y * unit) }
        var path = Path()
        if let face = YapMeshTicks.circle(state) {
            let middle = place(face.center), radius = face.radius * unit
            path.addEllipse(in: CGRect(x: middle.x - radius, y: middle.y - radius, width: radius * 2, height: radius * 2))
        }
        for line in YapMeshTicks.lines(state) { path.addLines(line.map(place)) }
        return path
    }
}

/// Waiting, delivered, read or not sent: told by its shape. Two ticks are orange as well, which is never the only sign.
/// It is as wide for each of them, so the time beside it stays where it is.
struct YapChatStateGlyph: View {
    let state: YapMeshDeliveryState
    /// Of the letters beside it.
    var size: CGFloat = YapChatType.footerSize
    var style: UIFont.TextStyle = .caption2
    /// In a row of the list, on paper.
    var isOnPaper = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var isRead: Bool { if case .read = state { return true } else { return false } }
    private var isNotSent: Bool { if case .notSent = state { return true } else { return false } }

    var body: some View {
        // As `Font.yap` scales the time.
        let height = min(UIFontMetrics(forTextStyle: style).scaledValue(for: size), size * 1.3), unit = height / YapMeshTicks.height
        let line = StrokeStyle(lineWidth: YapMeshTicks.stroke * unit, lineCap: .round, lineJoin: .round)
        Group {
            if isNotSent {
                Image(systemName: YapMeshWords.state(state).symbol).font(.system(size: height, weight: .semibold)).foregroundStyle(YapEditorialPalette.ochre)
            } else if isRead {
                YapChatTicks(state: state).stroke(isOnPaper ? YapChatPalette.readOnPaper : YapChatPalette.read, style: line)
            } else { YapChatTicks(state: state).stroke(style: line) }
        }
        .frame(width: YapMeshTicks.width * unit, height: height)
        .accessibilityElement()
        .accessibilityLabel(YapMeshWords.state(state).word)
    }
}

/// How loud a voice note is along its way. What has been heard is filled.
struct YapChatWaveform: View {
    let bars: [UInt8]
    let progress: Double
    let filled: Color
    let rest: Color

    var body: some View {
        Canvas { context, size in
            guard !bars.isEmpty else { return }
            let step = size.width / CGFloat(bars.count), width = max(1.5, step * 0.58)
            for (index, bar) in bars.enumerated() {
                let height = max(width, CGFloat(bar) / CGFloat(YapMeshWaveform.steps) * size.height)
                let rect = CGRect(x: CGFloat(index) * step + (step - width) / 2, y: (size.height - height) / 2, width: width, height: height)
                let isHeard = progress > 0 && Double(index) + 0.5 <= progress * Double(bars.count)
                context.fill(Path(roundedRect: rect, cornerRadius: width / 2), with: .color(isHeard ? filled : rest))
            }
        }
        // It runs with time, which goes the same way in every language.
        .environment(\.layoutDirection, .leftToRight)
    }
}

/// Privacy Lock is on: no name, no count and no time.
struct YapChatsLockedView: View {
    var body: some View {
        ContentUnavailableView(
            "Chats Are Locked", systemImage: "lock.fill", description: Text("Turn off Privacy Lock to read and send."))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .yapEditorialCanvas()
            .accessibilityIdentifier("chats_locked")
    }
}

/// An emoji as a picture, for the row of them at the top of a menu.
@MainActor
enum YapChatEmoji {
    static let all: [(emoji: String, name: String)] = [
        ("❤️", "Heart"), ("👍", "Thumbs Up"), ("😂", "Laughing"), ("😮", "Surprised"), ("😢", "Sad"), ("🙏", "Thank You")
    ]
    private static var drawn: [String: UIImage] = [:]

    static func image(_ emoji: String) -> UIImage {
        if let ready = drawn[emoji] { return ready }
        let text = emoji as NSString, font = [NSAttributedString.Key.font: UIFont.systemFont(ofSize: 26)], size = text.size(withAttributes: font)
        let image = UIGraphicsImageRenderer(size: size).image { _ in text.draw(at: .zero, withAttributes: font) }.withRenderingMode(.alwaysOriginal)
        drawn[emoji] = image
        return image
    }
}
