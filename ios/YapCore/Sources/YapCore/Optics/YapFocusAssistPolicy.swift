import Foundation

// What is drawn over the viewfinder to judge a photo by before it is taken: the edges that are sharp
// (peaking), the parts that are burnt out (zebras), and the middle of the picture, larger, while the
// focus is being turned (the loupe). None of it is ever in a photo.

public struct YapFocusAssist: Equatable, Sendable {
    public var showsPeaks: Bool
    public var showsZebras: Bool
    public var thresholds: YapFocusAssistThresholds

    public init(showsPeaks: Bool = false, showsZebras: Bool = false, thresholds: YapFocusAssistThresholds = .standard) {
        self.showsPeaks = showsPeaks
        self.showsZebras = showsZebras
        self.thresholds = thresholds
    }

    public var isAnything: Bool { showsPeaks || showsZebras }
}

/// Both in parts of the brightest there is, as it is written in a picture.
public struct YapFocusAssistThresholds: Equatable, Sendable {
    public static let edgeBounds = 0.04...0.6
    public static let clipBounds = 0.8...1.0

    /// How much has to change from one pixel to the next for an edge to be sharp.
    public let edge: Double
    /// As bright as this, and there is nothing more to be seen in it.
    public let clip: Double

    public static let standard = YapFocusAssistThresholds(edge: 0.16, clip: 0.96)

    public init(edge: Double, clip: Double) {
        func kept(_ value: Double, in bounds: ClosedRange<Double>, or usual: Double) -> Double {
            value.isFinite ? min(bounds.upperBound, max(bounds.lowerBound, value)) : usual
        }
        self.edge = kept(edge, in: Self.edgeBounds, or: 0.16)
        self.clip = kept(clip, in: Self.clipBounds, or: 0.96)
    }
}

public enum YapFocusAssistPolicy {
    /// The longer side of what is looked at.
    public static let longEdge = 960

    /// How long to wait between two frames. `nil`: too warm for any of it.
    public static func interval(for pressure: YapCameraPressure) -> TimeInterval? {
        switch pressure {
        case .nominal: return 1.0 / 20
        case .fair: return 1.0 / 12
        case .serious, .critical, .shutdown: return nil
        }
    }
}

public enum YapFocusLoupe {
    /// In points. It shows the middle of the viewfinder, wherever it is.
    public static let diameter = 152.0
    /// More than this, and all there is to see are the pixels of the viewfinder's own small frames.
    public static let magnification = 3.0
    /// It stays this long after the wheel is let go of.
    public static let linger: TimeInterval = 1.2

    /// The side of the square in the middle of a frame that the loupe shows, in the frame's pixels.
    ///
    /// By the long and the short sides, as the framelines: the frame lies as the sensor does, and not as
    /// the screen. `nil` without a frame or a screen.
    public static func side(
        frameWidth: Double, frameHeight: Double, viewportWidth: Double, viewportHeight: Double,
        diameter: Double = diameter, magnification: Double = magnification
    ) -> Double? {
        guard [frameWidth, frameHeight, viewportWidth, viewportHeight, diameter, magnification].allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        // The frame fills the screen: so many points to one of its pixels.
        let scale = max(
            max(viewportWidth, viewportHeight) / max(frameWidth, frameHeight), min(viewportWidth, viewportHeight) / min(frameWidth, frameHeight))
        return min(frameWidth, frameHeight, max(8, diameter / magnification / scale))
    }
}
