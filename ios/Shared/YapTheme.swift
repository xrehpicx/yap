import SwiftUI
import UIKit

/// Yap's colors for the host app. Surfaces and text are the system's own adaptive colors,
/// so every page follows Light, Dark and Increased Contrast like a built-in app.
///
/// Orange is an accent, never a fill: it marks the selected tab and the selected option
/// in a list. Buttons, toolbars, progress and icons use `control`, which is the label color.
public enum YapTheme {
    /// Signature warm orange `#FF6B2C`. Selection marks only.
    public static let accent = Color(red: 1.0, green: 0.420, blue: 0.173)
    /// Neutral tint for everything you can tap.
    public static let control = Color(uiColor: .label)

    public static let success = Color(uiColor: .systemGreen)
    public static let warning = Color(uiColor: .systemOrange)
    public static let danger = Color(uiColor: .systemRed)
    /// Live recording indicator, the same red iOS uses for recording.
    public static let recording = Color(uiColor: .systemRed)

    public static let background = Color(uiColor: .systemGroupedBackground)
    public static let surface = Color(uiColor: .secondarySystemGroupedBackground)
    public static let surfaceElevated = Color(uiColor: .tertiarySystemFill)
    public static let border = Color(uiColor: .separator)

    public static let textPrimary = Color(uiColor: .label)
    public static let textSecondary = Color(uiColor: .secondaryLabel)
    public static let textTertiary = Color(uiColor: .tertiaryLabel)
}

/// Thin audio bars that follow the input level. Monochrome by default.
public struct YapWaveformView: View {
    public var level: Double
    public var isActive: Bool
    public var barCount: Int
    public var tint: Color
    public var maxBarHeight: CGFloat
    public var barWidth: CGFloat
    public var spacing: CGFloat

    public init(
        level: Double,
        isActive: Bool,
        barCount: Int = 9,
        tint: Color = YapTheme.textPrimary,
        maxBarHeight: CGFloat = 28,
        barWidth: CGFloat = 3,
        spacing: CGFloat = 3
    ) {
        self.level = level
        self.isActive = isActive
        self.barCount = barCount
        self.tint = tint
        self.maxBarHeight = maxBarHeight
        self.barWidth = barWidth
        self.spacing = spacing
    }

    public var body: some View {
        TimelineView(.animation(minimumInterval: 0.08, paused: !isActive)) { timeline in
            let phase = timeline.date.timeIntervalSinceReferenceDate * 6.5
            HStack(alignment: .center, spacing: spacing) {
                ForEach(0..<barCount, id: \.self) { index in
                    Capsule()
                        .fill(tint.opacity(isActive ? 0.9 : 0.3))
                        .frame(width: barWidth, height: barHeight(index: index, phase: phase))
                }
            }
            .frame(height: maxBarHeight)
        }
        .accessibilityHidden(true)
    }

    private func barHeight(index: Int, phase: Double) -> CGFloat {
        let center = Double(barCount - 1) / 2.0
        let distance = abs(Double(index) - center) / max(1.0, center)
        let envelope = max(0.3, 1.0 - distance * 0.6)
        let wave = isActive ? (0.35 + 0.65 * abs(sin(phase + Double(index) * 0.72))) : 0.18
        let dynamicLevel = isActive ? max(0.25, min(1.0, level * 1.15 + 0.2)) : 0.2
        return max(barWidth, maxBarHeight * CGFloat(envelope * wave * dynamicLevel))
    }
}

public enum YapHaptics {
    public static func light() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    public static func medium() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    /// One step along something: a mark on a clip, a picture of the filmstrip, a cell of the grid.
    public static func selection() {
        UISelectionFeedbackGenerator().selectionChanged()
    }

    public static func success() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    public static func warning() {
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    public static func error() {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }
}
