import CoreGraphics
import Foundation

// How the keyboard sits under a hand: one-handed, taller or shorter, with a row of numbers,
// and how its tray meets the bottom of the screen. Geometry only; nothing here draws.

// MARK: - Preferences

/// What the user has set of all this. Decoding is tolerant: what is missing, or cannot be
/// read, is its default without costing the others.
public struct YapKeyboardErgonomics: Codable, Equatable, Sendable {
    public var oneHandedMode: YapOneHandedMode
    public var heightPreset: YapKeyboardHeightPreset
    /// `1` to `0` over the letters.
    public var showsNumberRow: Bool
    /// Flick down on a letter for its number or symbol.
    public var flickDownSymbols: Bool
    public var dockBlend: YapKeyboardDockBlend

    public static let `default` = YapKeyboardErgonomics()

    public init(
        oneHandedMode: YapOneHandedMode = .off,
        heightPreset: YapKeyboardHeightPreset = .standard,
        showsNumberRow: Bool = false,
        flickDownSymbols: Bool = true,
        dockBlend: YapKeyboardDockBlend = YapKeyboardDockBlend()
    ) {
        self.oneHandedMode = oneHandedMode
        self.heightPreset = heightPreset
        self.showsNumberRow = showsNumberRow
        self.flickDownSymbols = flickDownSymbols
        self.dockBlend = dockBlend
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        oneHandedMode = (try? c.decodeIfPresent(YapOneHandedMode.self, forKey: .oneHandedMode)) ?? d.oneHandedMode
        heightPreset = (try? c.decodeIfPresent(YapKeyboardHeightPreset.self, forKey: .heightPreset)) ?? d.heightPreset
        showsNumberRow = (try? c.decodeIfPresent(Bool.self, forKey: .showsNumberRow)) ?? d.showsNumberRow
        flickDownSymbols = (try? c.decodeIfPresent(Bool.self, forKey: .flickDownSymbols)) ?? d.flickDownSymbols
        dockBlend = (try? c.decodeIfPresent(YapKeyboardDockBlend.self, forKey: .dockBlend)) ?? d.dockBlend
    }
}

// MARK: - One-Handed

public enum YapOneHandedMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case off
    case left
    case right

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .off: return "Off"
        case .left: return "Left"
        case .right: return "Right"
        }
    }

    /// The other hand. Off stays off.
    public var swapped: YapOneHandedMode {
        switch self {
        case .off: return .off
        case .left: return .right
        case .right: return .left
        }
    }
}

/// Where the keys go in one-handed mode, and the strip beside them.
public struct YapOneHandedLayout: Equatable, Sendable {
    /// How much of the width the keys keep.
    public static let widthFraction: CGFloat = 0.82
    /// The least a finger should be given to hit.
    public static let minimumTarget: CGFloat = 44

    /// `off` where one-handed mode does not apply, whatever was asked for.
    public let mode: YapOneHandedMode
    /// What the keys are laid out in: `YapKeyLayoutRequest.availableWidth` is its width.
    public let keyboardFrame: CGRect
    /// What is left beside them, from top to bottom. `nil` when off.
    public let stripFrame: CGRect?
    /// The handle that moves the keyboard to the other hand, in the middle of the strip.
    public let swapHandleFrame: CGRect?
    /// The button that goes back to full width, at the strip's foot.
    public let expandFrame: CGRect?

    /// - Parameter isCompactLandscape: an iPhone on its side is held in both hands, and has
    ///   no one-handed mode.
    /// - Parameter scale: pixels to a point. Every edge is on a whole pixel.
    public static func resolve(
        mode: YapOneHandedMode, size: CGSize, isCompactLandscape: Bool = false, scale: CGFloat = 3
    ) -> YapOneHandedLayout {
        let width = size.width.isFinite ? max(size.width, 0) : 0
        let height = size.height.isFinite ? max(size.height, 0) : 0
        let scale = scale.isFinite && scale > 0 ? scale : 1
        let kept = (width * widthFraction * scale).rounded() / scale
        guard mode != .off, !isCompactLandscape, width > kept, height > 0 else {
            return YapOneHandedLayout(
                mode: .off, keyboardFrame: CGRect(x: 0, y: 0, width: width, height: height),
                stripFrame: nil, swapHandleFrame: nil, expandFrame: nil
            )
        }
        let strip = CGRect(x: mode == .left ? kept : 0, y: 0, width: width - kept, height: height)
        let keyboard = CGRect(x: mode == .left ? 0 : width - kept, y: 0, width: kept, height: height)

        // Both as wide as the strip, so its whole width can be hit. On a keyboard too low
        // for the two of them the handle gives way.
        let target = min(minimumTarget, height / 2)
        let expand = CGRect(x: strip.minX, y: height - target, width: strip.width, height: target)
        let handleHeight = min(max(minimumTarget * 2, target), height - target)
        let handleTop = min((height - handleHeight) / 2, expand.minY - handleHeight)
        let handle = CGRect(
            x: strip.minX, y: (max(handleTop, 0) * scale).rounded(.down) / scale,
            width: strip.width, height: handleHeight
        )
        return YapOneHandedLayout(
            mode: mode, keyboardFrame: keyboard, stripFrame: strip, swapHandleFrame: handle, expandFrame: expand
        )
    }

    /// A touch in the whole keyboard view, as the keys' own layout has it.
    public func keyboardPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - keyboardFrame.minX, y: point.y - keyboardFrame.minY)
    }
}

// MARK: - Height

public enum YapKeyboardHeightPreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case compact
    case standard
    case tall

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .compact: return "Compact"
        case .standard: return "Standard"
        case .tall: return "Tall"
        }
    }

    /// What a key's height, and the space between two rows, is multiplied by.
    public var scale: CGFloat {
        switch self {
        case .compact: return 0.9
        case .standard: return 1
        case .tall: return 1.12
        }
    }

    /// The measurements with this height: the keys and the space between rows, not the bar.
    /// An iPhone on its side has no height to give, and only gets shorter.
    public func applied(to metrics: YapKeyboardMetrics) -> YapKeyboardMetrics {
        let factor = metrics.widthClass == .compactLandscape ? min(scale, 1) : scale
        guard factor != 1 else { return metrics }
        var scaled = metrics
        scaled.keyHeight = (metrics.keyHeight * factor).rounded()
        scaled.rowGap = (metrics.rowGap * factor).rounded()
        return scaled
    }
}

// MARK: - Number Row

/// The row of `1` to `0` over the letters.
public enum YapKeyboardNumberRow {
    public static let digits = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"]
    /// A little lower than a letter key, as on the iPad.
    public static let heightFraction: CGFloat = 0.84

    /// Whether the deck has one: with the letters on, and not where the field has a keypad
    /// or an iPhone on its side has no room.
    public static func isShown(
        isEnabled: Bool, keyboardType: YapKeyboardType, layer: YapKeyboardLayer, isCompactLandscape: Bool
    ) -> Bool {
        isEnabled && !isCompactLandscape && !keyboardType.isKeypad && layer == .letters
    }

    public static func keyHeight(_ metrics: YapKeyboardMetrics) -> CGFloat {
        (metrics.keyHeight * heightFraction).rounded()
    }

    /// How much taller the keyboard is with it: the row and the space under it.
    public static func heightDelta(_ metrics: YapKeyboardMetrics) -> CGFloat {
        keyHeight(metrics) + metrics.rowGap
    }

    /// The ten keycaps, over `q` to `p`: as wide as they are and in line with them. `top` is
    /// where the letters began without the row; they begin `heightDelta` lower with it.
    public static func keyFrames(metrics: YapKeyboardMetrics, width: CGFloat, top: CGFloat) -> [CGRect] {
        let width = width.isFinite ? width : 0
        let count = CGFloat(digits.count)
        let key = max((width - 2 * metrics.sideGutter - (count - 1) * metrics.keyGap) / count, 1)
        return digits.indices.map { index in
            CGRect(
                x: metrics.sideGutter + CGFloat(index) * (key + metrics.keyGap), y: top,
                width: key, height: keyHeight(metrics)
            )
        }
    }
}

// MARK: - Dock

/// Whether the keyboard's tray fades into what is under it, the strip iOS keeps for Globe
/// and the microphone, or ends in an edge there.
public struct YapKeyboardDockBlend: Codable, Equatable, Sendable {
    public var blendWithBottomDock: Bool

    public init(blendWithBottomDock: Bool = true) {
        self.blendWithBottomDock = blendWithBottomDock
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        blendWithBottomDock = (try? c.decodeIfPresent(Bool.self, forKey: .blendWithBottomDock)) ?? true
    }

    /// One stop of a vertical gradient.
    public struct Stop: Equatable, Sendable {
        /// 0 at the keyboard's top to 1 at its bottom.
        public var location: CGFloat
        /// How much of the tray's color is left.
        public var opacity: CGFloat
    }

    /// How many points over the bottom the tray begins to fade.
    public static let fadeHeight: CGFloat = 36
    /// The most of a low keyboard the fade may take.
    public static let maximumFadeFraction: CGFloat = 0.35

    /// The tray's gradient. It is solid down to the fade, which eases in and out so that no
    /// line shows where it begins, and gone at the bottom. Without the blend it is solid
    /// all the way.
    public func stops(keyboardHeight: CGFloat) -> [Stop] {
        guard blendWithBottomDock, keyboardHeight.isFinite, keyboardHeight > 0 else {
            return [Stop(location: 0, opacity: 1), Stop(location: 1, opacity: 1)]
        }
        let fade = min(Self.fadeHeight / keyboardHeight, Self.maximumFadeFraction)
        let steps = 6
        return [Stop(location: 0, opacity: 1)] + (0...steps).map { step in
            let t = CGFloat(step) / CGFloat(steps)
            return Stop(location: step == steps ? 1 : 1 - fade + fade * t, opacity: 1 - t * t * (3 - 2 * t))
        }
    }
}
