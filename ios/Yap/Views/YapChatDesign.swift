import SwiftUI
import UIKit
import YapCore
import YapMesh

// How Chats looks: yours is ink, theirs is paper, and orange is only what is live and now. Glass is what floats
// over the page. Before iOS 26 that is the thin material, and with Reduce Transparency a card.

enum YapChatPalette {
    /// `#121212` in Light and `#3A3A3D` in Dark; black and white themselves with Increase Contrast.
    static let mine = dynamic(0x121212, 0x3A3A3D, contrast: (0x000000, 0xFFFFFF))
    static let mineText = dynamic(0xF7F3EA, 0xF5F5F5, contrast: (0xFFFFFF, 0x000000))
    /// Under what is quiet in a bubble: the time, a strip. 4.5 to 1 on either.
    static let mineQuiet = dynamic(0xB9B5AC, 0xC9C9CC, contrast: (0xFFFFFF, 0x000000))
    static let theirsQuiet = dynamic(0x66635D, 0xA9A9AE, contrast: (0x000000, 0xFFFFFF))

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
    static let joined: CGFloat = 6
    static let target: CGFloat = 44

    /// How wide a bubble may be. By the width alone: with the keyboard up any page is wider than it is high.
    static func bubble(_ page: CGSize) -> CGFloat { page.width * (page.width > 600 ? 0.6 : 0.78) }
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

/// A bubble without a tail. Within a cluster the corners on the sender's side are small.
struct YapChatBubbleShape: InsettableShape {
    let isMine: Bool
    let isFirst: Bool
    let isLast: Bool
    var inset: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let round = YapChatMetrics.radius, joined = YapChatMetrics.joined
        let top = isFirst ? round : joined, bottom = isLast ? round : joined
        return UnevenRoundedRectangle(
            topLeadingRadius: isMine ? round : top, bottomLeadingRadius: isMine ? round : bottom,
            bottomTrailingRadius: isMine ? bottom : round, topTrailingRadius: isMine ? top : round, style: .continuous
        ).path(in: rect.insetBy(dx: inset, dy: inset))
    }

    func inset(by amount: CGFloat) -> YapChatBubbleShape {
        var shape = self
        shape.inset += amount
        return shape
    }
}

/// Waiting, delivered, read or not sent: told by its shape, never by a colour.
struct YapChatStateGlyph: View {
    let state: YapMeshDeliveryState
    var size: CGFloat = 11

    private var isRead: Bool { if case .read = state { return true } else { return false } }

    var body: some View {
        HStack(spacing: -size * 0.42) {
            Image(systemName: YapMeshWords.state(state).symbol)
            if isRead { Image(systemName: "checkmark") }
        }
        .font(.yap(size, .semibold, relativeTo: .caption2, limit: 1.3))
        .accessibilityHidden(true)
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
